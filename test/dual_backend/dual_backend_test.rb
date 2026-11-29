# frozen_string_literal: true

# Dual-backend tests run only under `rake test:dual`, which boots the dummy
# app with ActiveRecord AND Mongoid active in one process
# (GENEVA_DRIVE_ORM=dual) - see test/dual_helper.rb
return unless ENV["GENEVA_DRIVE_ORM"] == "dual"
require "dual_helper"

# Both persistence backends, first-class, in one process: an ActiveRecord
# workflow and a Mongoid workflow run side by side through the real executor
# and the real job path, jobs route to the right backend, housekeeping sweeps
# both in one run, and the two after-commit mechanisms stay out of each
# other's way.
class DualBackendTest < ActiveSupport::TestCase
  # Captures Measurometer gauge/metric calls for assertions.
  class GaugeRecorder
    attr_reader :gauges
    def initialize = @gauges = []
    def set_gauge(name, value, tags = {}) = @gauges << {name: name.to_s, value: value, tags: tags}
    def instrument(*, &blk) = blk&.call
    def add_distribution_value(*) = nil
    def increment_counter(*) = nil
  end

  class ArTwoStepWorkflow < GenevaDrive::Workflow
    step :step_one do
      Thread.current[:dual_ar_steps] << :step_one
    end

    step :step_two do
      Thread.current[:dual_ar_steps] << :step_two
    end
  end

  class MongoTwoStepWorkflow < GenevaDrive::MongoidWorkflow
    step :step_one do
      Thread.current[:dual_mongo_steps] << :step_one
    end

    step :step_two do
      Thread.current[:dual_mongo_steps] << :step_two
    end
  end

  setup do
    Thread.current[:dual_ar_steps] = []
    Thread.current[:dual_mongo_steps] = []
  end

  teardown do
    Thread.current[:dual_ar_steps] = nil
    Thread.current[:dual_mongo_steps] = nil
  end

  test "workflow_backends lists both backends" do
    assert_equal [GenevaDrive::Workflow, GenevaDrive::MongoidWorkflow], GenevaDrive.workflow_backends
  end

  test "the Mongoid backend was loaded lazily, not required by the dual boot" do
    # The dual boot of the dummy app deliberately has no
    # `require "geneva_drive/mongoid"` (see test/dummy/config/application.rb);
    # the backend is only here because referencing its constants autoloaded it.
    assert GenevaDrive.mongoid_backend_loaded?
    assert defined?(GenevaDrive::MongoidStepExecution)
  end

  test "booting the dual app does not load the Mongoid backend until a constant is referenced" do
    script = <<~RUBY
      require File.expand_path(#{File.expand_path("../dummy/config/environment", __dir__).inspect})
      raise "backend loaded by the boot itself" if GenevaDrive.mongoid_backend_loaded?
      klass = GenevaDrive::MongoidWorkflow
      raise "autoload did not load the backend" unless GenevaDrive.mongoid_backend_loaded?
      raise "not a class" unless klass.is_a?(Class)
      print "DUAL-LAZY-OK"
    RUBY

    env = {"GENEVA_DRIVE_ORM" => "dual", "RAILS_ENV" => "test"}
    output = IO.popen(env, ["bundle", "exec", "ruby", "-e", script], err: [:child, :out], &:read)

    assert $?.success?, "subprocess failed: #{output}"
    assert_includes output, "DUAL-LAZY-OK"
  end

  test "an AR workflow and a Mongoid workflow each run to completion through the job path" do
    ar_workflow = ArTwoStepWorkflow.create!(hero: create_user)
    mongo_workflow = MongoTwoStepWorkflow.create!(hero: create_mongo_user)

    perform_enqueued_jobs_now

    assert_equal "finished", ar_workflow.reload.state
    assert_equal "finished", mongo_workflow.reload.state
    assert_equal [:step_one, :step_two], Thread.current[:dual_ar_steps]
    assert_equal [:step_one, :step_two], Thread.current[:dual_mongo_steps]

    assert_equal 2, ar_workflow.step_executions.where(state: "completed").count
    assert_equal 2, mongo_workflow.step_executions.where(state: "completed").count
  end

  test "jobs carry the backend routing argument and route to the correct model" do
    ar_workflow = ArTwoStepWorkflow.create!(hero: create_user)
    mongo_workflow = MongoTwoStepWorkflow.create!(hero: create_mongo_user)

    jobs = ActiveJob::Base.queue_adapter.enqueued_jobs
    assert_equal 2, jobs.size

    deserialized = jobs.map { |job| ActiveJob::Arguments.deserialize(job[:args]) }

    ar_execution = ar_workflow.step_executions.first
    mongo_execution = mongo_workflow.step_executions.first

    # The ActiveRecord job keeps its historical one-argument form; the Mongoid
    # job carries its step execution class as the second argument.
    ar_args = deserialized.find { |args| args.first == ar_execution.id }
    mongo_args = deserialized.find { |args| args.first == mongo_execution.id }

    assert_equal [ar_execution.id], ar_args
    assert_equal [mongo_execution.id, "GenevaDrive::MongoidStepExecution"], mongo_args
    assert_kind_of BSON::ObjectId, mongo_args.first

    # Each id resolves in its own backend...
    assert_equal ar_execution, GenevaDrive::StepExecution.find(ar_args.first)
    assert_equal mongo_execution, GenevaDrive::MongoidStepExecution.find(mongo_args.first)

    # ...and the backends hold only their own records - no cross-pollination.
    assert_equal [ar_execution.id], GenevaDrive::StepExecution.ids
    assert_equal [mongo_execution.id], GenevaDrive::MongoidStepExecution.pluck(:_id)
    assert_empty GenevaDrive::MongoidStepExecution.where(_id: ar_execution.id).to_a

    # Running the jobs with exactly those arguments completes both workflows.
    perform_enqueued_jobs_now
    assert_equal "finished", ar_workflow.reload.state
    assert_equal "finished", mongo_workflow.reload.state
  end

  test "HousekeepingJob sweeps both backends in one run" do
    original_delete_after = GenevaDrive.delete_completed_workflows_after
    GenevaDrive.delete_completed_workflows_after = 30.days

    ar_workflow = ArTwoStepWorkflow.create!(hero: create_user)
    mongo_workflow = MongoTwoStepWorkflow.create!(hero: create_mongo_user)
    perform_enqueued_jobs_now
    assert_equal "finished", ar_workflow.reload.state
    assert_equal "finished", mongo_workflow.reload.state

    ar_workflow.update!(transitioned_at: 31.days.ago)
    mongo_workflow.update!(transitioned_at: 31.days.ago)

    results = GenevaDrive::HousekeepingJob.perform_now

    assert_equal 2, results[:workflows_cleaned_up]
    assert_equal 4, results[:step_executions_cleaned_up]
    assert_not GenevaDrive::Workflow.exists?(ar_workflow.id)
    assert_equal 0, GenevaDrive::MongoidWorkflow.where(_id: mongo_workflow.id).count
    assert_equal 0, GenevaDrive::StepExecution.count
    assert_equal 0, GenevaDrive::MongoidStepExecution.count
  ensure
    GenevaDrive.delete_completed_workflows_after = original_delete_after
  end

  test "housekeeping gauge totals aggregate across backends instead of overwriting each other" do
    recorder = GaugeRecorder.new
    Measurometer.drivers << recorder

    ArTwoStepWorkflow.create!(hero: create_user)
    MongoTwoStepWorkflow.create!(hero: create_mongo_user)
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear

    GenevaDrive::HousekeepingJob.perform_now

    # One workflow per backend sits in "ready": the untagged total must be
    # the sum across backends (2), not the last backend's count (1).
    untagged_ready = recorder.gauges.select { |g| g[:name] == "geneva_drive.ready" && g[:tags].empty? }
    assert_equal 1, untagged_ready.size, "the untagged total must be set exactly once"
    assert_equal 2, untagged_ready.first[:value]

    # The per-class gauges stay per backend, disambiguated by the tag.
    tagged_ready = recorder.gauges.select { |g| g[:name] == "geneva_drive.ready" && g[:tags].any? }
    assert_equal({"DualBackendTest::ArTwoStepWorkflow" => 1, "DualBackendTest::MongoTwoStepWorkflow" => 1},
      tagged_ready.to_h { |g| [g[:tags][:workflow], g[:value]] })

    # The waiting totals share gauge names between backends too.
    untagged_waiting = recorder.gauges.select { |g| g[:name] == "geneva_drive.waiting_step_executions" && g[:tags].empty? }
    assert_equal 1, untagged_waiting.size, "the untagged waiting total must be set exactly once"
    assert_equal 0, untagged_waiting.first[:value]
  ensure
    Measurometer.drivers.delete(recorder)
  end

  test "the after-commit mechanisms of the two backends do not interfere" do
    original_enqueue_after_commit = GenevaDrive.enqueue_after_commit
    GenevaDrive.enqueue_after_commit = true

    user = create_user
    mongo_user = create_mongo_user
    jobs = ActiveJob::Base.queue_adapter.enqueued_jobs
    jobs.clear

    # An ActiveRecord transaction defers the AR enqueue to its commit, but a
    # Mongoid workflow created inside it is NOT held hostage by it - the
    # Mongoid backend only defers on MongoDB transactions.
    ActiveRecord::Base.transaction do
      ArTwoStepWorkflow.create!(hero: user)
      assert_equal 0, jobs.size, "the AR enqueue must wait for the AR commit"

      MongoTwoStepWorkflow.create!(hero: mongo_user)
      assert_equal 1, jobs.size, "the Mongoid enqueue must not wait on the AR transaction"
    end
    assert_equal 2, jobs.size, "the AR enqueue must fire on the AR commit"
    perform_enqueued_jobs_now

    # And the mirror image: a MongoDB transaction defers the Mongoid enqueue
    # to its commit, while an AR workflow created inside it enqueues on its
    # own (committed) terms immediately. Fresh heroes: the workflows above
    # are still ongoing, and a hero can only have one ongoing workflow of a
    # given type per backend.
    other_user = create_user(email: "second@example.com")
    other_mongo_user = create_mongo_user(email: "second-mongo@example.com")
    GenevaDrive::MongoidWorkflow.with_session do |session|
      session.with_transaction do
        MongoTwoStepWorkflow.create!(hero: other_mongo_user)
        assert_equal 0, jobs.size, "the Mongoid enqueue must wait for the MongoDB commit"

        ArTwoStepWorkflow.create!(hero: other_user)
        assert_equal 1, jobs.size, "the AR enqueue must not wait on the MongoDB transaction"
      end
    end
    assert_equal 2, jobs.size, "the Mongoid enqueue must fire on the MongoDB commit"

    # Everything that was enqueued is runnable and routes correctly.
    perform_enqueued_jobs_now
    assert_equal 2, GenevaDrive::Workflow.where(state: "finished").count
    assert_equal 2, GenevaDrive::MongoidWorkflow.where(state: "finished").count
  ensure
    GenevaDrive.enqueue_after_commit = original_enqueue_after_commit
  end
end
