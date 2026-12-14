# frozen_string_literal: true

require "test_helper"

class ExceptionReportingTest < ActiveSupport::TestCase
  include GenevaDrive::TestHelpers

  class TransientError < StandardError; end
  class ExpectedError < StandardError; end
  class PrepareError < StandardError; end

  class PolicyWorkflow < GenevaDrive::Workflow
    class_attribute :error_to_raise

    on_exception ExpectedError, action: :cancel!, report: :never
    on_exception TransientError, action: :reattempt!, max_reattempts: 2, terminal_action: :pause!, report: :terminal_only

    step :work do
      raise self.class.error_to_raise
    end
  end

  class PreconditionWorkflow < GenevaDrive::Workflow
    class_attribute :error_to_raise

    on_exception TransientError, action: :reattempt!, max_reattempts: 1, terminal_action: :pause!, report: :terminal_only

    cancel_if { raise self.class.error_to_raise }

    step :work do
    end
  end

  class PrepareExceptionWorkflow < GenevaDrive::Workflow
    class_attribute :error_to_raise

    on_exception PrepareError, action: :pause!, report: :never

    def hero
      raise self.class.error_to_raise
    end

    step :work do
    end
  end

  class MissingStepWorkflow < GenevaDrive::Workflow
    step :present do
    end
  end

  setup do
    @user = create_user
  end

  test "marks exceptions suppressed by report: :never" do
    PolicyWorkflow.error_to_raise = ExpectedError.new("expected")
    workflow = PolicyWorkflow.create!(hero: @user)

    error = nil
    assert_no_error_reported do
      error = assert_raises(ExpectedError) { perform_next_step(workflow) }
    end

    assert GenevaDrive.report_suppressed?(error)
    assert_equal "canceled", workflow.reload.state
  end

  test "marks report: :terminal_only exceptions during reattempts and clears the mark on terminal failure" do
    reused_error = TransientError.new("transient")
    PolicyWorkflow.error_to_raise = reused_error
    workflow = PolicyWorkflow.create!(hero: @user)

    2.times do
      error = nil
      assert_no_error_reported do
        error = assert_raises(TransientError) { perform_next_step(workflow) }
      end
      assert GenevaDrive.report_suppressed?(error)
    end

    reported = assert_error_reported(TransientError) do
      error = assert_raises(TransientError) { perform_next_step(workflow) }
      refute GenevaDrive.report_suppressed?(error)
    end

    assert_same reused_error, reported.error
    assert_equal "paused", workflow.reload.state
  end

  test "does not mark exceptions reported under default report: :always" do
    PolicyWorkflow.error_to_raise = RuntimeError.new("boom")
    workflow = PolicyWorkflow.create!(hero: @user)

    error = nil
    assert_error_reported(RuntimeError) do
      error = assert_raises(RuntimeError) { perform_next_step(workflow) }
    end

    refute GenevaDrive.report_suppressed?(error)
  end

  test "marks frozen exceptions suppressed and clears them on terminal failure or next execution" do
    frozen_error = TransientError.new("frozen transient").freeze
    PolicyWorkflow.error_to_raise = frozen_error
    workflow = PolicyWorkflow.create!(hero: @user)

    2.times do
      error = nil
      assert_no_error_reported do
        error = assert_raises(TransientError) { perform_next_step(workflow) }
      end
      assert GenevaDrive.report_suppressed?(error)
    end

    assert_error_reported(TransientError) do
      error = assert_raises(TransientError) { perform_next_step(workflow) }
      refute GenevaDrive.report_suppressed?(error)
    end
  end

  test "clears frozen suppressed exception marker at the start of the next execution" do
    frozen_error = ExpectedError.new("frozen expected").freeze
    PolicyWorkflow.error_to_raise = frozen_error
    first_workflow = PolicyWorkflow.create!(hero: @user)

    assert_raises(ExpectedError) { perform_next_step(first_workflow) }
    assert GenevaDrive.report_suppressed?(frozen_error)

    other_workflow = MissingStepWorkflow.create!(hero: @user)
    perform_next_step(other_workflow)

    refute GenevaDrive.report_suppressed?(frozen_error)
  end

  test "marks precondition exceptions suppressed by report: :terminal_only" do
    PreconditionWorkflow.error_to_raise = TransientError.new("precondition transient")
    workflow = PreconditionWorkflow.create!(hero: @user)

    error = nil
    assert_no_error_reported do
      error = assert_raises(TransientError) { perform_next_step(workflow) }
    end
    assert GenevaDrive.report_suppressed?(error)

    assert_error_reported(TransientError) do
      terminal_error = assert_raises(TransientError) { perform_next_step(workflow) }
      refute GenevaDrive.report_suppressed?(terminal_error)
    end
  end

  test "marks prepare_execution exceptions suppressed by report: :never" do
    PrepareExceptionWorkflow.error_to_raise = PrepareError.new("prepare failed")
    workflow = PrepareExceptionWorkflow.create!(hero: @user)

    error = nil
    assert_no_error_reported do
      error = assert_raises(PrepareError) { perform_next_step(workflow) }
    end

    assert GenevaDrive.report_suppressed?(error)
    assert_equal "paused", workflow.reload.state
  end

  test "does not mark exceptions raised outside exception policies" do
    workflow = MissingStepWorkflow.create!(hero: @user)
    workflow.step_executions.first.update!(step_name: "deleted_step")

    error = assert_raises(GenevaDrive::StepNotDefinedError) { perform_next_step(workflow) }

    refute GenevaDrive.report_suppressed?(error)
  end

  test "returns false for nil and non-exception values" do
    refute GenevaDrive.report_suppressed?(nil)
    refute GenevaDrive.report_suppressed?("not an exception")
    refute GenevaDrive.report_suppressed?(StandardError.new("plain"))
  end
end
