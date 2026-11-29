# frozen_string_literal: true

# Mongoid tests run only under `rake test:mongoid`, which boots the dummy app
# against MongoDB (GENEVA_DRIVE_ORM=mongoid) - see test/mongoid_helper.rb
return unless ENV["GENEVA_DRIVE_ORM"] == "mongoid"
require "mongoid_helper"

# Focused coverage for the Mongoid housekeeping scale fixes: the derived
# prunable_after field (set only on terminal workflows, backed by a partial
# index), the terminal sweep that range-scans it, and the gauge queries that
# count only the bounded non-terminal states instead of scanning the whole
# collection.
class PrunableAfterAndGaugesTest < ActiveSupport::TestCase
  class AlphaWorkflow < GenevaDrive::MongoidWorkflow
    step :one do
    end

    step :two do
    end
  end

  class BetaWorkflow < GenevaDrive::MongoidWorkflow
    step :only do
    end
  end

  setup do
    @user = create_user
  end

  # --- prunable_after maintenance ---

  test "prunable_after is absent while the workflow is ready" do
    workflow = AlphaWorkflow.create!(hero: @user)
    assert_equal "ready", workflow.state
    assert_nil workflow.prunable_after
    assert_nil raw_prunable_after(workflow.id),
      "a ready workflow must stay out of the terminal partial index"
  end

  test "prunable_after is absent while the workflow is performing or paused" do
    workflow = AlphaWorkflow.create!(hero: @user, allow_multiple: true)

    workflow.transition_to!("performing")
    assert_nil workflow.reload.prunable_after

    workflow.transition_to!("paused")
    assert_nil workflow.reload.prunable_after
    assert_nil raw_prunable_after(workflow.id)
  end

  test "prunable_after equals transitioned_at when the workflow finishes" do
    workflow = AlphaWorkflow.create!(hero: @user)
    workflow.transition_to!("finished")
    workflow.reload

    assert_not_nil workflow.prunable_after
    assert_in_delta workflow.transitioned_at, workflow.prunable_after, 0.001
  end

  test "prunable_after equals transitioned_at when the workflow is canceled" do
    workflow = AlphaWorkflow.create!(hero: @user)
    workflow.transition_to!("canceled")
    workflow.reload

    assert_not_nil workflow.prunable_after
    assert_in_delta workflow.transitioned_at, workflow.prunable_after, 0.001
  end

  test "prunable_after tracks a later transitioned_at edit on a terminal workflow" do
    workflow = AlphaWorkflow.create!(hero: @user)
    workflow.transition_to!("finished")
    workflow.update!(transitioned_at: 40.days.ago)
    workflow.reload

    assert_in_delta 40.days.ago, workflow.prunable_after, 1.0
  end

  test "only terminal workflows appear in a prunable_after range query" do
    ready = AlphaWorkflow.create!(hero: @user, allow_multiple: true)
    paused = AlphaWorkflow.create!(hero: @user, allow_multiple: true)
    paused.transition_to!("paused")
    finished = AlphaWorkflow.create!(hero: @user, allow_multiple: true)
    finished.transition_to!("finished")
    canceled = AlphaWorkflow.create!(hero: @user, allow_multiple: true)
    canceled.transition_to!("canceled")

    matched = GenevaDrive::MongoidWorkflow
      .where(:prunable_after.lt => 1.year.from_now)
      .pluck(:_id)

    assert_equal [finished.id, canceled.id].sort, matched.sort
    refute_includes matched, ready.id
    refute_includes matched, paused.id
  end

  # --- the terminal sweep ---

  test "sweep deletes only terminal workflows older than the cutoff" do
    old_finished = AlphaWorkflow.create!(hero: @user, allow_multiple: true)
    old_finished.transition_to!("finished")
    old_finished.update!(transitioned_at: 40.days.ago)

    old_canceled = AlphaWorkflow.create!(hero: @user, allow_multiple: true)
    old_canceled.transition_to!("canceled")
    old_canceled.update!(transitioned_at: 40.days.ago)

    recent_finished = AlphaWorkflow.create!(hero: @user, allow_multiple: true)
    recent_finished.transition_to!("finished")
    recent_finished.update!(transitioned_at: 2.days.ago)

    ongoing = AlphaWorkflow.create!(hero: @user, allow_multiple: true)

    swept = GenevaDrive::MongoidWorkflow.sweep_terminal_workflows!(
      30.days.ago, 25, logger: Logger.new(IO::NULL)
    )

    assert_equal 2, swept[:workflows]
    refute GenevaDrive::MongoidWorkflow.where(_id: old_finished.id).exists?
    refute GenevaDrive::MongoidWorkflow.where(_id: old_canceled.id).exists?
    assert GenevaDrive::MongoidWorkflow.where(_id: recent_finished.id).exists?
    assert GenevaDrive::MongoidWorkflow.where(_id: ongoing.id).exists?
  end

  test "sweep cascade-deletes step executions and signals of pruned workflows, and batches" do
    GenevaDrive.housekeeping_batch_size = 2

    terminal_ids = 3.times.map do
      workflow = AlphaWorkflow.create!(hero: @user, allow_multiple: true)
      workflow.signal!(:noise, idempotency_key: "k-#{workflow.id}")
      workflow.transition_to!("finished")
      workflow.update!(transitioned_at: 40.days.ago)
      workflow.id
    end

    swept = GenevaDrive::MongoidWorkflow.sweep_terminal_workflows!(
      30.days.ago, 2, logger: Logger.new(IO::NULL)
    )

    assert_equal 3, swept[:workflows]
    assert_equal 3, swept[:signals]
    assert_operator swept[:step_executions], :>=, 3
    assert_equal 0, GenevaDrive::MongoidStepExecution.where(:workflow_id.in => terminal_ids).count
    assert_equal 0, GenevaDrive::MongoidSignal.where(:workflow_id.in => terminal_ids).count
  ensure
    GenevaDrive.housekeeping_batch_size = 100
  end

  # --- gauge queries count only the bounded non-terminal states ---

  test "housekeeping_state_type_counts returns only non-terminal states" do
    ready = AlphaWorkflow.create!(hero: @user, allow_multiple: true)
    assert ready

    performing = AlphaWorkflow.create!(hero: @user, allow_multiple: true)
    performing.transition_to!("performing")

    paused = AlphaWorkflow.create!(hero: @user, allow_multiple: true)
    paused.transition_to!("paused")

    finished = AlphaWorkflow.create!(hero: @user, allow_multiple: true)
    finished.transition_to!("finished")

    canceled = BetaWorkflow.create!(hero: @user, allow_multiple: true)
    canceled.transition_to!("canceled")

    counts = GenevaDrive::MongoidWorkflow.housekeeping_state_type_counts

    states = counts.keys.map(&:first).uniq.sort
    assert_equal %w[paused performing ready], states,
      "terminal states must never be counted"

    assert_equal 1, counts[["ready", AlphaWorkflow.name]]
    assert_equal 1, counts[["performing", AlphaWorkflow.name]]
    assert_equal 1, counts[["paused", AlphaWorkflow.name]]
    refute counts.key?(["finished", AlphaWorkflow.name])
    refute counts.key?(["canceled", BetaWorkflow.name])
  end

  test "counts_by_workflow_type resolves per-type counts without plucking ids into Ruby" do
    # Two parked AlphaWorkflow, one parked BetaWorkflow.
    2.times { park(AlphaWorkflow) }
    park(BetaWorkflow)

    counts = GenevaDrive::MongoidStepExecution.counts_by_workflow_type(
      GenevaDrive::MongoidStepExecution.waiting
    )

    assert_equal 2, counts[AlphaWorkflow.name]
    assert_equal 1, counts[BetaWorkflow.name]
    assert_equal 3, counts.values.sum
  end

  private

  # Reads prunable_after straight off the stored BSON, so an absent field reads
  # back as nil without Mongoid's field default masking it.
  def raw_prunable_after(id)
    doc = GenevaDrive::MongoidWorkflow.collection.find(_id: id).first
    doc["prunable_after"]
  end

  # Parks a fresh workflow of the given class waiting on a signal, returning it.
  def park(workflow_class)
    user = create_user(email: "p-#{SecureRandom.hex(4)}@example.com")
    workflow = workflow_class.create!(hero: user, allow_multiple: true)
    execution = workflow.current_execution
    execution.update!(state: "waiting", waiting_since: Time.current)
    workflow
  end
end
