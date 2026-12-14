# frozen_string_literal: true

# Executes a single step within a workflow context.
# Handles flow control signals, exception handling, and state transitions.
#
# The Executor owns the step execution and workflow during execution,
# using pessimistic locking to ensure atomicity of state transitions.
#
# Execution phases:
# 1. Acquire locks, validate states, transition to executing/performing
# 2. Release locks, execute user code (step block)
# 3. Acquire locks, handle flow control result, transition to final states
#
# @api private
class GenevaDrive::Executor
  # Valid state transitions for step executions
  STEP_TRANSITIONS = {
    "scheduled" => %w[scheduled waiting in_progress canceled skipped failed completed],
    "waiting" => %w[scheduled canceled skipped],
    "in_progress" => %w[in_progress completed failed canceled skipped]
  }.freeze

  # Valid state transitions for workflows
  WORKFLOW_TRANSITIONS = {
    "ready" => %w[ready performing canceled paused finished],
    "performing" => %w[ready performing canceled paused finished]
  }.freeze

  # Result of a resumable step interrupting itself mid-iteration: the current
  # execution completes with outcome "continued" and a successor execution is
  # created to carry on from the persisted cursor. `wait` optionally delays
  # the successor.
  Interruption = Struct.new(:wait)

  # Executes a step execution with full flow control and exception handling.
  # Handles both regular steps and resumable (cursor-iterating) steps.
  #
  # @param step_execution [GenevaDrive::StepExecution] the step to execute
  # @param logger [Logger, nil] optional base logger to inject into the workflow.
  #   If provided, this logger will be used as the base for all workflow logging,
  #   with workflow and step-specific tags added on top. This allows callers
  #   (background jobs, controllers, etc.) to pass in a logger that already
  #   has appropriate context tags (e.g., job_id, request_id).
  # @param interruptible [Boolean] whether resumable steps respect interruption
  #   conditions (max_iterations, max_runtime, shutdown, external pause/cancel).
  #   Test helpers pass false to run a resumable step to completion in one call.
  # @param max_iterations [Integer, nil] overrides the step definition's
  #   max_iterations for this execution (used by the run_iterations test helper)
  # @return [void]
  #
  # @example Execute with a pre-tagged logger from a background job
  #   logger = Rails.logger.tagged("job_id=#{job_id}")
  #   GenevaDrive::Executor.execute!(step_execution, logger: logger)
  def self.execute!(step_execution, logger: nil, interruptible: true, max_iterations: nil)
    new.call(step_execution, logger: logger, interruptible: interruptible, max_iterations: max_iterations)
  end

  # Performs the step execution.
  #
  # @param step_execution [GenevaDrive::StepExecution] the step to execute
  # @param logger [Logger, nil] optional base logger to inject into the workflow
  # @param interruptible [Boolean] whether resumable steps respect interruption conditions
  # @param max_iterations [Integer, nil] per-execution override of the step's max_iterations
  # @return [void]
  def call(step_execution, logger: nil, interruptible: true, max_iterations: nil)
    @step_execution = step_execution
    @workflow = step_execution.workflow
    @interruptible = interruptible
    @max_iterations_override = max_iterations
    Thread.current[:geneva_drive_suppressed_exception] = nil

    # Build the full logger chain (base -> workflow -> step tags) and inject
    # it so step code calling `logger` gets the fully-tagged step execution
    # logger. Falls back to Rails.logger if no logger is provided.
    step_logger = build_step_logger(logger || Rails.logger, step_execution)
    Rails.error.set_context(geneva_drive: error_context)

    @workflow.with_logger(step_logger) do
      step_execution.with_logger(step_logger) do
        execute_with_logger(step_execution)
      end
    end
  end

  # Checks if a resumable step should be interrupted at a checkpoint.
  # Called by IterableStep during checkpoint!.
  #
  # @param iterations [Integer, nil] iterations completed so far in this execution
  # @return [Boolean]
  def should_interrupt?(iterations: nil)
    # If interruption is disabled (e.g., in tests), never interrupt
    return false unless @interruptible

    max_iterations = @max_iterations_override || (@step_definition.respond_to?(:max_iterations) ? @step_definition.max_iterations : nil)
    return true if max_iterations && iterations && iterations >= max_iterations
    return true if max_runtime_exceeded?
    return true if job_should_exit?
    return true if workflow_interrupted?
    false
  end

  private

  # Executes the step with the current logger configuration.
  #
  # @param step_execution [GenevaDrive::StepExecution] the step to execute
  # @return [void]
  def execute_with_logger(step_execution)
    @logger = step_execution.logger
    # Phase 1: Acquire locks, validate, and prepare for execution
    @logger.debug("Preparing execution context")
    step_def = prepare_execution
    return unless step_def

    @step_definition = step_def
    @start_time = Time.current

    # Phase 2: Execute step block (locks released). The signal this execution
    # is attached to (if any) is injected for the duration, so step code can
    # read `received_signal`.
    flow_result = @workflow.with_received_signal(@received_signal) do
      @logger.debug("Running before_step_execution hook")
      @workflow.before_step_execution(@step_execution)

      @logger.debug("Running the actual step code")
      result = @workflow.around_step_execution(@step_execution) do
        execute_step(step_def)
      end

      @logger.debug("Running after_step_execution hook")
      @workflow.after_step_execution(@step_execution)

      result
    end

    # Phase 3: Acquire locks and handle result
    @logger.info("Finished step with outcome #{flow_result.inspect}")
    finalize_execution(flow_result)
  end

  attr_reader :step_execution, :workflow, :logger

  # Builds execution context to attach to Error Monitoring reports.
  #
  # @return [Hash]
  def error_context
    {
      workflow_id: workflow.id,
      workflow_class: workflow.class.name,
      step_execution_id: step_execution.id,
      step_name: step_execution.step_name,
      hero_type: workflow.hero_type,
      hero_id: workflow.hero_id
    }.compact
  end

  # Builds a fully-tagged logger for the step execution.
  # Adds workflow tags and step execution tags to the base logger.
  #
  # @param base_logger [Logger] the base logger (typically from the job)
  # @param step_execution [GenevaDrive::StepExecution] the step execution
  # @return [Logger] the fully-tagged logger
  def build_step_logger(base_logger, step_execution)
    workflow = step_execution.workflow

    # Wrap with TaggedLogging and add workflow tags
    tagged_logger = ActiveSupport::TaggedLogging.new(base_logger)
    tag_parts = [workflow.class.name, " id=", workflow.to_param]
    if workflow.hero_id.present?
      tag_parts.concat([" hero_type=", workflow.hero_type, " hero_id=", workflow.hero_id])
    end
    workflow_tag = tag_parts.join
    workflow_logger = tagged_logger.tagged(workflow_tag)

    # Add step execution tags
    workflow_logger.tagged("execution_id=#{step_execution.id} step_name=#{step_execution.step_name}")
  end

  # Executes the step block with instrumentation.
  #
  # For resumable steps, the block receives an IterableStep and runs inside a
  # catch(:interrupt) so that checkpoints (and skip_to!) can interrupt the
  # iteration. An interrupt is normalized into an {Interruption} result.
  #
  # @param step_def [StepDefinition]
  # @return [Symbol, FlowControlSignal, Hash, Interruption] the execution result
  def execute_step(step_def)
    payload = instrumentation_payload
    payload[:step_name] = step_def.name

    ActiveSupport::Notifications.instrument("step.geneva_drive", payload) do |p|
      result = catch(:flow_control) do
        run_step_code(step_def)
      rescue => e
        logger.error("Encountered #{e.class}, cleaning up and re-raising")
        # Don't transition here - just capture the error info
        capture_exception(e, step_def)
      end

      p[:outcome] = case result
      when :completed then :completed
      when GenevaDrive::Executor::Interruption then :interrupted
      when GenevaDrive::FlowControlSignal then result.action
      when Hash then :exception
      end
      p[:exception] = result[:error] if result.is_a?(Hash)
      p[:wait] = result.wait if result.is_a?(GenevaDrive::Executor::Interruption)

      result
    end
  end

  # Runs the user's step code, handling the resumable interrupt channel.
  #
  # @param step_def [StepDefinition]
  # @return [Symbol, Interruption] :completed, or an Interruption for resumable steps
  def run_step_code(step_def)
    unless step_def.resumable?
      step_def.execute_in_context(workflow)
      return :completed
    end

    iter = GenevaDrive::IterableStep.new(
      step_def.name,
      step_execution.cursor_value,
      execution: step_execution,
      resumed: step_execution.resuming?,
      interrupter: self
    )

    # catch(:interrupt) returns:
    # - :completed if the block finishes normally
    # - nil if throw :interrupt (immediate successor)
    # - Duration/Numeric if throw :interrupt, wait (delayed successor)
    result = catch(:interrupt) do
      step_def.execute_in_context(workflow, iter)
      :completed
    end

    (result == :completed) ? :completed : Interruption.new(result)
  end

  # Finalizes execution with instrumentation.
  #
  # @param flow_result [Symbol, FlowControlSignal, Hash]
  # @return [void]
  def finalize_execution(flow_result)
    payload = instrumentation_payload
    payload[:step_name] = step_execution.step_name

    ActiveSupport::Notifications.instrument("finalize.geneva_drive", payload) do |p|
      finalize_with_lock(flow_result)

      # Add outcome based on final workflow state after finalization
      p[:workflow_state] = workflow.state
      p[:step_state] = step_execution.state
    end
  end

  # Builds the common instrumentation payload.
  #
  # @return [Hash]
  def instrumentation_payload
    payload = {
      execution_id: step_execution.id,
      workflow_id: workflow.id,
      workflow_class: workflow.class.name
    }
    payload[:resumable] = true if resumable_step?
    payload
  end

  # Phase 1: Validates states and transitions to executing.
  # Returns step definition or nil if execution should abort.
  # May raise StepNotDefinedError or PreconditionError after transaction commits.
  #
  # @return [StepDefinition, nil] step definition or nil to abort
  # @raise [StepNotDefinedError] if step is not defined
  # @raise [PreconditionError] if cancel_if/skip_if raises exception
  def prepare_execution
    exception_to_raise = nil

    result = with_execution_lock do
      # Validate step execution can start
      unless step_execution.state == "scheduled"
        logger.info("Step execution #{step_execution.id} is already #{step_execution.state.inspect}, skipping duplicate job")

        next nil
      end

      # Validate workflow is in a state that allows execution
      unless %w[ready performing].include?(workflow.state)
        logger.info("Workflow #{workflow.id} is #{workflow.state.inspect}, cannot execute step — canceling step execution")

        step_execution.update!(
          state: "canceled",
          canceled_at: Time.current,
          finished_at: Time.current,
          outcome: "canceled"
        )
        next nil
      end

      # Check hero exists (unless workflow opts out)
      if workflow.hero.blank? && !workflow.class._may_proceed_without_hero
        logger.info("Workflow #{workflow.id} has no hero and requires one — canceling workflow")
        transition_step!("canceled", outcome: "canceled")
        transition_workflow!("canceled")
        next nil
      end

      # Get step definition (needed for exception handling policy)
      step_def = step_execution.step_definition

      # Check step definition exists
      unless step_def
        error_message = "Step '#{step_execution.step_name}' is not defined in #{workflow.class.name}"
        logger.error(error_message)

        step_execution.update!(error_message: error_message)
        transition_step!("failed", outcome: "failed")
        transition_workflow!("paused")
        exception_to_raise = GenevaDrive::StepNotDefinedError.new(
          error_message,
          step_execution: step_execution,
          workflow: workflow
        )
        next nil
      end

      # A step declared with `removed_step` is a gravestone: scheduling stopped
      # spooling executions for it, but one scheduled before the removal was
      # deployed can still arrive here. The author of the removal has already
      # said this step no longer needs to happen, so skip it and move on rather
      # than pausing the workflow the way an undeclared removal does.
      if step_def.removed?
        logger.info("Step '#{step_execution.step_name}' is declared removed_step — skipping it and continuing")

        transition_step!("skipped", outcome: "skipped")
        # The execution may have been carrying a signal when the step was
        # removed under it; settle it here rather than leaving it claimed
        # forever, exactly as a skip_if skip does.
        workflow.settle_signal_for_skipped!(step_execution)
        transition_workflow!("ready")
        workflow.schedule_next_step!
        next nil
      end

      # Resumable steps need the cursor and continues_from_id columns. Fail
      # loudly (instead of degrading) - without cursor persistence an
      # interrupted iteration would silently restart from the beginning.
      if step_def.resumable? && !GenevaDrive::StepExecution.resumable_columns?
        error_message = "Step '#{step_execution.step_name}' is a resumable_step, but the cursor and " \
          "continues_from_id columns are missing from geneva_drive_step_executions. " \
          "Run `bin/rails generate geneva_drive:install` and migrate."
        logger.error(error_message)

        step_execution.update!(error_message: error_message)
        transition_step!("failed", outcome: "failed")
        transition_workflow!("paused")
        exception_to_raise = GenevaDrive::StepConfigurationError.new(error_message)
        next nil
      end

      # Steps that wait for a signal need the signal_id and waiting_since
      # columns. Fail loudly (instead of degrading) - without them a step
      # would run without the event it was written to react to.
      if step_def.waits_for_signal? && !GenevaDrive::StepExecution.signal_columns?
        error_message = "Step '#{step_execution.step_name}' declares wait_for:, but the signal_id and " \
          "waiting_since columns are missing from geneva_drive_step_executions. " \
          "Run `bin/rails generate geneva_drive:install` and migrate."
        logger.error(error_message)

        step_execution.update!(error_message: error_message)
        transition_step!("failed", outcome: "failed")
        transition_workflow!("paused")
        exception_to_raise = GenevaDrive::StepConfigurationError.new(error_message)
        next nil
      end

      # Evaluate preconditions with instrumentation
      precondition_result = evaluate_preconditions(step_def)
      if precondition_result[:abort]
        exception_to_raise = precondition_result[:exception]
        next nil
      end

      # The rendezvous, receiver side: skip_if has had its say (skip beats
      # wait), so now find the signal or park. Parking ends the job without
      # enqueueing anything - dispatch will wake us.
      if step_def.waits_for_signal? && run_signal_gate(step_def) == :parked
        next nil
      end

      # All checks passed - transition to in_progress
      logger.debug("Step may be performed - changing state flags and proceeding to perform")

      transition_step!("in_progress")
      transition_workflow!("performing") if workflow.ready?

      # Set current_step_name to the step being executed.
      # Don't advance next_step_name here - it already points to this step
      # (set by create_step_execution). We only advance it after successful
      # completion, so that resume! on a failed step will retry it.
      workflow.update!(current_step_name: step_def.name)

      logger.info("Resuming from cursor: #{step_execution.cursor_value.inspect}") if step_execution.resuming?

      step_def
    rescue => e
      exception_to_raise = handle_prepare_exception(e)
      nil
    end

    raise exception_to_raise if exception_to_raise
    result
  end

  # The receiver side of the rendezvous. Runs under the workflow and step
  # execution locks, inside prepare_execution.
  #
  # An execution that already carries an attachment pin (dispatch woke it, or
  # it inherited the pin from its predecessor) runs straight away. Otherwise
  # the oldest matching non-consumed signal is attached, and failing that the
  # execution parks.
  #
  # @param step_def [StepDefinition] the waiting step's definition
  # @return [Symbol] :attached or :parked
  def run_signal_gate(step_def)
    if step_execution.signal_id.present?
      @received_signal = step_execution.signal
      logger.info("Step is attached to signal #{step_execution.signal_id}, proceeding")
      return :attached
    end

    matcher = step_def.signal_matcher
    candidate = workflow.attachable_signals.detect { |signal| matcher.matches?(signal) }

    unless candidate
      logger.info("No signal matching #{matcher} has arrived, parking step execution")
      transition_step!("waiting")
      step_execution.update!(waiting_since: Time.current)
      return :parked
    end

    logger.info("Attaching signal #{candidate.id} (#{candidate.name}) to step execution")
    candidate.claim!
    step_execution.update!(signal_id: candidate.id)
    @received_signal = candidate
    :attached
  end

  # Books one clean resolution against the attached signal. Called from
  # finalization on clean outcomes only (completion, skip, finished!), right
  # after the step's own terminal transition and in the same transaction: a
  # crash before commit resolves nothing and completes nothing, so replay
  # stays coherent.
  #
  # The signal only flips to consumed once every chain attached to it has
  # resolved - for a single claimant that is this very moment, and when one
  # signal has been dispatched onto several executions it is whichever of
  # them finishes last. Reattempts, failures and cancellations deliberately
  # leave the signal claimed, so the retry (or resume) re-attaches to it and
  # sees the same payload while the audit trail reads truthfully.
  #
  # @return [void]
  def resolve_attached_signal!
    return unless GenevaDrive::StepExecution.signal_columns?
    return if step_execution.signal_id.blank?

    signal = step_execution.signal
    return unless signal

    signal.record_consumption!
    if signal.state == "consumed"
      logger.info("Consumed signal #{signal.id} (#{signal.name}) after #{signal.consumed} clean resolution(s)")
    else
      logger.info("Signal #{signal.id} (#{signal.name}) stays claimed - other attached executions are unresolved")
    end
  end

  # Evaluates preconditions (cancel_if and skip_if) with instrumentation.
  #
  # @param step_def [StepDefinition]
  # @return [Hash] result with :abort and optional :exception keys
  def evaluate_preconditions(step_def)
    payload = instrumentation_payload
    payload[:step_name] = step_def.name

    ActiveSupport::Notifications.instrument("precondition.geneva_drive", payload) do |p|
      # Check blanket cancel_if conditions (with exception handling)
      begin
        logger.debug("Evaluating cancel_if conditions")
        if should_cancel_workflow?
          logger.info("cancel_if condition matched, canceling workflow")
          transition_step!("canceled", outcome: "canceled")
          transition_workflow!("canceled")
          p[:outcome] = :canceled
          return {abort: true}
        end
      rescue => e
        logger.error("Exception in cancel_if evaluation: #{e.class} - #{e.message}")
        p[:outcome] = :exception
        p[:exception] = e
        return {abort: true, exception: handle_precondition_exception(e, step_def)}
      end

      # Check skip_if condition (with exception handling)
      begin
        logger.debug("Evaluating skip_if condition for step")
        if step_def.should_skip?(workflow)
          logger.info("skip_if condition matched, skipping step")
          transition_step!("skipped", outcome: "skipped")
          # The step may have been woken by a signal and only then decided it
          # had nothing to do (or a retry re-attached before skip_if flipped).
          # Skipping settles that event instead of leaving it for the next
          # waiter on the same name.
          workflow.settle_signal_for_skipped!(step_execution)
          transition_workflow!("ready")
          workflow.schedule_next_step!
          p[:outcome] = :skipped
          return {abort: true}
        end
      rescue => e
        logger.error("Exception in skip_if evaluation: #{e.class} - #{e.message}")
        p[:outcome] = :exception
        p[:exception] = e
        return {abort: true, exception: handle_precondition_exception(e, step_def)}
      end

      p[:outcome] = :passed
      {abort: false}
    end
  end

  # Phase 3: Handles the execution result and performs final state transitions.
  # Re-raises original exception after the transaction commits.
  #
  # @param flow_result [Symbol, FlowControlSignal, Hash] the execution result
  # @return [void]
  def finalize_with_lock(flow_result)
    exception_to_raise = nil

    with_execution_lock do
      # Verify step is still in_progress (guard against external changes)
      unless step_execution.in_progress?
        logger.warn(
          "Step execution #{step_execution.id} state changed during execution: #{step_execution.state}"
        )
        next
      end

      # Verify workflow is still in performing state
      unless workflow.performing?
        logger.warn(
          "Workflow #{workflow.id} state unexpectedly changed during execution: #{workflow.state}"
        )
        if flow_result.is_a?(Interruption) && workflow.paused?
          # A resumable step was interrupted because the workflow got paused
          # externally mid-iteration. Preserve the cursor handoff: complete
          # this execution with the "workflow_paused" marker so resume! can
          # create a successor that continues from the cursor.
          transition_step!("completed", outcome: "workflow_paused")
        else
          transition_step!("canceled", outcome: "canceled")
        end
        next
      end

      case flow_result
      when :completed
        handle_completion
      when Interruption
        handle_continuation(wait: flow_result.wait)
      when GenevaDrive::FlowControlSignal
        handle_flow_control_signal(flow_result)
      when Hash
        # Exception was captured - handle it and capture for re-raising
        exception_to_raise = handle_captured_exception(flow_result)
      end

      # Clear current_step_name - the step is no longer executing
      workflow.update!(current_step_name: nil)
    end

    raise exception_to_raise if exception_to_raise
  end

  # Acquires locks on both step_execution and workflow in a consistent order.
  # Locks are released when the block returns.
  #
  # @yield block to execute with locks held
  # @return [Object] result of the block
  def with_execution_lock
    # Lock in consistent order (workflow first) to prevent deadlocks
    # with_lock automatically reloads the record before yielding
    workflow.with_lock do
      step_execution.with_lock do
        yield
      end
    end
  end

  # Transitions step execution to a new state with validation.
  #
  # @param new_state [String]
  # @param outcome [String, nil]
  # @raise [InvalidStateTransition] if transition is not allowed
  # @return [void]
  def transition_step!(new_state, outcome: nil)
    current_state = step_execution.state
    allowed = STEP_TRANSITIONS[current_state] || []

    unless allowed.include?(new_state)
      raise GenevaDrive::InvalidStateTransition,
        "Cannot transition step execution from '#{current_state}' to '#{new_state}'"
    end

    outcome_msg = outcome ? " (outcome: #{outcome})" : ""
    logger.debug("Step execution state: #{current_state} -> #{new_state}#{outcome_msg}")

    attrs = {state: new_state}
    attrs[:outcome] = outcome if outcome

    case new_state
    when "in_progress"
      attrs[:started_at] = Time.current
    when "completed"
      attrs[:completed_at] = Time.current
      attrs[:finished_at] = Time.current
    when "failed"
      attrs[:failed_at] = Time.current
      attrs[:finished_at] = Time.current
    when "skipped"
      attrs[:skipped_at] = Time.current
      attrs[:finished_at] = Time.current
    when "canceled"
      attrs[:canceled_at] = Time.current
      attrs[:finished_at] = Time.current
    end

    step_execution.update!(attrs)
  end

  # Transitions workflow to a new state with validation.
  # No-op if already in the target state.
  #
  # @param new_state [String]
  # @raise [InvalidStateTransition] if transition is not allowed
  # @return [void]
  def transition_workflow!(new_state)
    current_state = workflow.state
    return if current_state == new_state # No-op for same state

    allowed = WORKFLOW_TRANSITIONS[current_state] || []

    unless allowed.include?(new_state)
      raise GenevaDrive::InvalidStateTransition,
        "Cannot transition workflow from '#{current_state}' to '#{new_state}'"
    end

    attrs = {state: new_state}
    if %w[finished canceled paused].include?(new_state)
      attrs[:transitioned_at] = Time.current
    end

    workflow.update!(attrs)
  end

  # Checks if any blanket cancel conditions are true.
  #
  # @return [Boolean]
  def should_cancel_workflow?
    workflow.class._cancel_conditions.any? do |condition|
      evaluate_condition(condition)
    end
  end

  # Evaluates a condition in the workflow context.
  #
  # @param condition [Symbol, Proc, Object]
  # @return [Boolean]
  def evaluate_condition(condition)
    case condition
    when Symbol
      workflow.send(condition)
    when Proc
      workflow.instance_exec(&condition)
    else
      !!condition
    end
  end

  # Default exception policy: pause the workflow. Used as the ultimate
  # fallback at the bottom of every resolution stack.
  DEFAULT_EXCEPTION_POLICY = GenevaDrive::ExceptionPolicy.new(:pause!).freeze

  # Captures exception info without performing transitions.
  #
  # @param error [Exception]
  # @param step_def [StepDefinition]
  # @return [Hash] captured exception context
  def capture_exception(error, step_def)
    {type: :exception, error: error, step_def: step_def}
  end

  # Reports an exception via Rails.error.report based on the resolved policy's
  # report setting. Called after policy resolution so that expected exceptions
  # (e.g. rate limiting) can suppress error reporting.
  #
  # @param error [Exception]
  # @param result [Hash] the policy result with :report and optional :terminal keys
  # @return [void]
  def report_exception(error, result)
    case result[:report]
    when :never
      GenevaDrive.mark_report_suppressed!(error)
      return
    when :terminal_only
      unless result[:terminal]
        GenevaDrive.mark_report_suppressed!(error)
        return
      end
    end
    GenevaDrive.clear_report_suppressed!(error)
    Rails.error.report(error)
  end

  # Handles exceptions that occur during pre-condition evaluation (cancel_if, skip_if).
  # Builds a resolution policy, applies it, and returns the original exception
  # to be re-raised after the transaction commits.
  #
  # @param error [Exception] the exception that occurred
  # @param step_def [StepDefinition] the step definition
  # @return [Exception] the original exception to be re-raised
  def handle_precondition_exception(error, step_def)
    logger.error("Pre-condition evaluation failed: #{error.class} - #{error.message}")

    result = apply_resolution_policy(error, step_def)
    report_exception(error, result)
    apply_policy_result(result, reattempt_reason: "precondition")

    error
  end

  # Handles unexpected exceptions that occur during prepare_execution before
  # the step actually runs (e.g., NameError when hero_type references a
  # non-existent class).
  # Returns the original exception to be re-raised after the transaction commits.
  #
  # @param error [Exception] the exception that occurred
  # @return [Exception] the original exception to be re-raised
  def handle_prepare_exception(error)
    logger.error("Unexpected exception during prepare_execution: #{error.class} - #{error.message}")

    # Try to get step_def for policy resolution, but it may not be available yet
    step_def = begin
      step_execution.step_definition
    rescue
      nil
    end

    step_execution.update!(error_attributes_for(error))
    transition_step!("failed", outcome: "failed")

    combined = build_resolution_policy(step_def)
    count = consecutive_reattempt_count(step_def&.name || step_execution.step_name)
    result = combined.apply(error, reattempt_count: count, workflow: workflow)
    result ||= {action: :pause, error: error}
    report_exception(error, result)
    apply_prepare_policy_result(result)

    error
  end

  # Handles successful step completion.
  #
  # @return [void]
  def handle_completion
    logger.info("Step completed successfully, scheduling next step")
    transition_step!("completed", outcome: "success")
    resolve_attached_signal!
    transition_workflow!("ready")
    workflow.schedule_next_step!
  end

  # Handles a resumable step interrupting itself mid-iteration: completes the
  # current execution with outcome "continued" and creates a successor
  # execution that carries on from the persisted cursor.
  #
  # @param wait [ActiveSupport::Duration, Numeric, nil] optional delay before the successor runs
  # @return [void]
  def handle_continuation(wait: nil)
    wait_msg = wait ? " (continuing after #{wait.inspect})" : ""
    logger.info("Resumable step interrupted at cursor #{step_execution.cursor_value.inspect}#{wait_msg}")
    transition_step!("completed", outcome: "continued")
    transition_workflow!("ready")
    workflow.create_successor_execution!(step_execution, wait: wait)
  end

  # Handles a captured exception based on the resolved exception policy.
  # Returns the original exception to be re-raised after the transaction commits.
  #
  # @param context [Hash] captured exception context
  # @return [Exception] the original exception to be re-raised
  def handle_captured_exception(context)
    error = context[:error]
    step_def = context[:step_def]

    result = apply_resolution_policy(error, step_def)
    report_exception(error, result)
    apply_policy_result(result, reattempt_reason: "exception_policy")

    error
  end

  # Builds a combined exception policy from step-level, class-level, and
  # default policies, then applies it to the error.
  #
  # @param error [Exception] the exception that was raised
  # @param step_def [StepDefinition, nil] the step definition
  # @return [Hash] policy result (see {ExceptionPolicy#apply})
  def apply_resolution_policy(error, step_def)
    combined = build_resolution_policy(step_def)
    count = consecutive_reattempt_count(step_def&.name || step_execution.step_name)
    combined.apply(error, reattempt_count: count, workflow: workflow)
  end

  # Builds a combined exception policy that includes step-level, class-level,
  # and default policies in precedence order.
  #
  # The resulting {CombinedExceptionPolicy} walks policies in order:
  # 1. Step-level policies (if explicitly set, in definition order)
  # 2. Class-level specific policies (most recently defined first)
  # 3. Class-level blanket policies (most recently defined first)
  # 4. Default pause policy (always matches — guarantees a result)
  #
  # @param step_def [StepDefinition, nil] the step definition
  # @return [GenevaDrive::CombinedExceptionPolicy]
  def build_resolution_policy(step_def)
    policies = []

    policies << step_def.exception_policy if step_def&.exception_policy

    class_reversed = workflow.class._exception_policies.reverse
    policies.concat(class_reversed.select(&:specific?))
    policies.concat(class_reversed.select(&:blanket?))

    policies << DEFAULT_EXCEPTION_POLICY

    GenevaDrive::CombinedExceptionPolicy.new(policies)
  end

  # Applies a policy result to the step execution and workflow.
  # This is the single place where policy decisions become state transitions.
  #
  # @param result [Hash] policy result with :action, :wait, and :error keys
  # @param reattempt_reason [String] reason for reattempt metadata
  # @return [void]
  def apply_policy_result(result, reattempt_reason:)
    error = result[:error]

    case result[:action]
    when :reattempt
      logger.info("Exception policy: reattempt!")
      transition_step!("completed", outcome: "reattempted")
      write_reattempt_metadata(reattempt_reason, error: error)
      transition_workflow!("ready")
      if resumable_step?
        # Resumable steps continue from the persisted cursor via a successor
        # execution instead of a fresh (cursor-less) execution.
        workflow.create_successor_execution!(step_execution, wait: result[:wait])
      else
        workflow.reschedule_current_step!(wait: result[:wait])
      end
    when :cancel
      logger.info("Exception policy: cancel!")
      step_execution.update!(error_attributes_for(error))
      transition_step!("failed", outcome: "canceled")
      transition_workflow!("canceled")
    when :skip
      logger.info("Exception policy: skip!")
      transition_step!("skipped", outcome: "skipped")
      resolve_attached_signal!
      transition_workflow!("ready")
      workflow.schedule_next_step!
    when :pause
      logger.info("Exception policy: pause!")
      step_execution.update!(error_attributes_for(error))
      transition_step!("failed", outcome: "failed")
      transition_workflow!("paused")
    when :finished
      logger.info("Exception policy: finished!")
      transition_step!("completed", outcome: "success")
      resolve_attached_signal!
      transition_workflow!("finished")
    else
      logger.info("Exception policy: default (pause!)")
      step_execution.update!(error_attributes_for(error))
      transition_step!("failed", outcome: "failed")
      transition_workflow!("paused")
    end
  end

  # Applies a policy result during the prepare phase.
  # In prepare phase, the step has already been transitioned to "failed",
  # so only the workflow state transition is needed.
  #
  # @param result [Hash] policy result with :action and :wait keys
  # @return [void]
  def apply_prepare_policy_result(result)
    case result[:action]
    when :reattempt
      logger.info("Prepare exception policy: reattempt!")
      transition_workflow!("ready")
      if resumable_step?
        workflow.create_successor_execution!(step_execution, wait: result[:wait])
      else
        workflow.reschedule_current_step!(wait: result[:wait])
      end
    when :cancel
      logger.info("Prepare exception policy: cancel!")
      transition_workflow!("canceled")
    when :skip
      logger.info("Prepare exception policy: skip!")
      transition_workflow!("ready")
      workflow.schedule_next_step!
    else
      logger.info("Prepare exception policy: pause!")
      transition_workflow!("paused")
    end
  end

  # Writes reattempt reason (and exception info when present) to step
  # execution metadata and persists.
  #
  # @param reason [String] the reattempt reason
  # @param error [Exception, nil] the exception that triggered the reattempt
  # @return [void]
  def write_reattempt_metadata(reason, error: nil)
    step_execution.write_metadata("reattempt_reason", reason)
    write_exception_metadata(error) if error
    step_execution.save! if step_execution.changed?
  end

  # Writes exception details into metadata for future migration away
  # from dedicated error columns. Silent no-op without the column.
  #
  # @param error [Exception]
  # @return [void]
  def write_exception_metadata(error)
    step_execution.write_metadata("exception", {
      "class" => error.class.name,
      "message" => error.message,
      "backtrace" => error.backtrace
    })
  end

  # Builds the attributes hash for storing error information on a step execution.
  # Conditionally includes error_class_name if the column exists (migration may not have run yet).
  # Also double-writes the error into metadata for future migration away from dedicated columns.
  #
  # @param error [Exception]
  # @return [Hash]
  def error_attributes_for(error)
    attrs = {
      error_message: error.message,
      error_backtrace: error.backtrace&.join("\n")
    }
    attrs[:error_class_name] = error.class.name if step_execution.has_attribute?(:error_class_name)
    write_exception_metadata(error)
    attrs
  end

  # Counts consecutive exception-policy reattempts for the current step.
  # Only counts reattempts caused by exception policies (not flow-control reattempts).
  #
  # @param step_name [String] the step name to count reattempts for
  # @return [Integer] the number of consecutive exception-policy reattempts
  def consecutive_reattempt_count(step_name)
    # Find the most recent non-reattempt completion for this step
    # (success, skipped, canceled, failed - anything that isn't a reattempt)
    last_non_reattempt_id = workflow.step_executions
      .where(step_name: step_name, state: "completed")
      .where.not(outcome: "reattempted")
      .order(created_at: :desc)
      .pick(:id)

    # Count reattempts after that point (or all reattempts if no prior success)
    scope = workflow.step_executions.where(step_name: step_name, outcome: "reattempted")
    scope = scope.where("id > ?", last_non_reattempt_id) if last_non_reattempt_id

    GenevaDrive::StepExecution.count_error_reattempts(scope)
  end

  # Checks if the max reattempts limit has been exceeded using policy-level max_reattempts.
  #
  # Handles a flow control signal.
  #
  # @param signal [FlowControlSignal]
  # @return [void]
  def handle_flow_control_signal(signal)
    logger.debug("Handling flow control signal: #{signal.action}")

    case signal.action
    when :cancel
      logger.info("Processing cancel signal: canceling workflow")
      transition_step!("canceled", outcome: "canceled")
      transition_workflow!("canceled")

    when :pause
      logger.info("Processing pause signal: pausing workflow")
      if resumable_step?
        # Complete with the "workflow_paused" marker so the cursor is
        # preserved and resume! can continue from it via a successor.
        transition_step!("completed", outcome: "workflow_paused")
      else
        transition_step!("canceled", outcome: "canceled")
      end
      transition_workflow!("paused")

    when :reattempt
      wait_msg = signal.options[:wait] ? " after #{signal.options[:wait].inspect}" : ""
      logger.info("Processing reattempt signal: rescheduling step#{wait_msg}")
      if resumable_step? && signal.options[:rewind]
        logger.info("Rewinding cursor for reattempt")
        step_execution.update!(cursor: nil)
      end
      transition_step!("completed", outcome: "reattempted")
      write_reattempt_metadata("flow_control")
      transition_workflow!("ready")
      if resumable_step?
        workflow.create_successor_execution!(step_execution, wait: signal.options[:wait])
      else
        workflow.reschedule_current_step!(wait: signal.options[:wait])
      end

    when :skip
      logger.info("Processing skip signal: scheduling next step")
      transition_step!("skipped", outcome: "skipped")
      resolve_attached_signal!
      transition_workflow!("ready")
      workflow.schedule_next_step!

    when :finished
      logger.info("Processing finished signal: finishing workflow")
      transition_step!("completed", outcome: "success")
      resolve_attached_signal!
      transition_workflow!("finished")

    when :suspend
      # Only reachable from resumable steps: FlowControl#suspend! raises
      # when called from a non-resumable step.
      wait = signal.options[:wait]
      logger.info("Processing suspend signal: completing and creating successor")
      transition_step!("completed", outcome: "continued")
      transition_workflow!("ready")
      workflow.create_successor_execution!(step_execution, wait: wait)
    end
  end

  # Whether the step being executed is a resumable (cursor-iterating) step.
  # Falls back to looking up the step definition when called before
  # prepare_execution has completed (e.g. from precondition handling).
  #
  # @return [Boolean]
  def resumable_step?
    step_def = @step_definition || begin
      step_execution.step_definition
    rescue
      nil
    end
    !!step_def&.resumable?
  end

  # Checks if max runtime has been exceeded for the current execution.
  #
  # @return [Boolean]
  def max_runtime_exceeded?
    max_runtime = @step_definition.respond_to?(:max_runtime) ? @step_definition.max_runtime : nil
    return false unless max_runtime
    return false unless @start_time
    Time.current - @start_time > max_runtime
  end

  # Checks if the job should exit (e.g., Sidekiq shutdown).
  #
  # The process-wide flag is raised by Sidekiq's :quiet event (see the
  # engine). Asking Sidekiq::CLI directly does not work: the CLI has no
  # stopping? of its own, only its launcher does.
  #
  # @return [Boolean]
  def job_should_exit?
    Thread.current[:geneva_drive_should_exit] || GenevaDrive.exit_requested?
  end

  # Checks if the workflow has been externally paused or canceled.
  #
  # @return [Boolean]
  def workflow_interrupted?
    workflow.reload
    workflow.paused? || workflow.canceled?
  end
end

# Raised when an invalid state transition is attempted.
class GenevaDrive::InvalidStateTransition < StandardError; end
