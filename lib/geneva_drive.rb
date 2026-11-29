# frozen_string_literal: true

require "active_support"
require "active_support/core_ext/integer/time"
require "active_support/core_ext/numeric/time"
require "geneva_drive/version"
require "geneva_drive/engine"
require "measurometer"

# GenevaDrive provides durable workflows for Rails applications.
#
# It offers a clean DSL for defining multi-step workflows that execute
# asynchronously, with strong guarantees around idempotency, concurrency
# control, and state management.
#
# @example Defining a workflow
#   class SignupWorkflow < GenevaDrive::Workflow
#     step :send_welcome_email do
#       WelcomeMailer.welcome(hero).deliver_later
#     end
#
#     step :send_reminder, wait: 2.days do
#       ReminderMailer.remind(hero).deliver_later
#     end
#   end
#
# @example Starting a workflow
#   SignupWorkflow.create!(hero: current_user)
#
module GenevaDrive
  # Core classes
  autoload :FlowControlSignal, "geneva_drive/flow_control"
  autoload :InvalidStateError, "geneva_drive/flow_control"
  autoload :StepConfigurationError, "geneva_drive/flow_control"
  autoload :StepExecutionError, "geneva_drive/flow_control"
  autoload :StepNotDefinedError, "geneva_drive/flow_control"
  autoload :CursorTooLargeError, "geneva_drive/flow_control"
  autoload :SignalPayloadTooLargeError, "geneva_drive/flow_control"
  autoload :WorkflowNotOngoing, "geneva_drive/flow_control"
  autoload :StepFailedError, "geneva_drive/flow_control"
  autoload :PreconditionError, "geneva_drive/flow_control"
  autoload :FlowControl, "geneva_drive/flow_control"
  autoload :StepDefinition, "geneva_drive/step_definition"
  autoload :ResumableStepDefinition, "geneva_drive/resumable_step_definition"
  autoload :RemovedStepDefinition, "geneva_drive/removed_step_definition"
  autoload :StepCollection, "geneva_drive/step_collection"
  autoload :WorkflowDsl, "geneva_drive/workflow_dsl"
  autoload :WorkflowBehavior, "geneva_drive/workflow_behavior"
  autoload :StepExecutionBehavior, "geneva_drive/step_execution_behavior"
  autoload :SignalBehavior, "geneva_drive/signal_behavior"
  autoload :Workflow, "geneva_drive/workflow"
  autoload :StepExecution, "geneva_drive/step_execution"
  autoload :Signal, "geneva_drive/signal"
  autoload :SignalMatcher, "geneva_drive/signal_matcher"
  autoload :IterableStep, "geneva_drive/iterable_step"
  autoload :Executor, "geneva_drive/executor"
  autoload :InvalidStateTransition, "geneva_drive/executor"
  autoload :ExceptionPolicy, "geneva_drive/exception_policy"
  autoload :BackoffStrategies, "geneva_drive/backoff_strategies"
  autoload :JobOptions, "geneva_drive/job_options"
  autoload :CombinedExceptionPolicy, "geneva_drive/combined_exception_policy"
  autoload :JsonColumn, "geneva_drive/json_column"
  autoload :MigrationHelpers, "geneva_drive/migration_helpers"
  autoload :TestHelpers, "geneva_drive/test_helpers"

  # The Mongoid (MongoDB) backend. These all point at the one entry point,
  # geneva_drive/mongoid, so referencing any of them loads the whole backend -
  # including its load-time side effects (the ActiveJob ObjectId serializer,
  # the Mongo::Session after-commit queue, the Mongoid::Factory fallback).
  # The mongoid gem is a soft dependency: referencing these constants without
  # it raises an actionable LoadError. `require "geneva_drive/mongoid"` keeps
  # working and is equivalent - just no longer necessary.
  autoload :MongoidWorkflow, "geneva_drive/mongoid"
  autoload :MongoidStepExecution, "geneva_drive/mongoid"
  autoload :MongoidSignal, "geneva_drive/mongoid"
  autoload :DocumentLock, "geneva_drive/mongoid"
  autoload :EnumField, "geneva_drive/mongoid"
  autoload :MongoidMetadataAccessor, "geneva_drive/mongoid"
  autoload :ObjectIdSerializer, "geneva_drive/mongoid"

  # Dispatchers
  autoload :ActiveJobDispatcher, "geneva_drive/dispatchers/active_job_dispatcher"
  autoload :SidekiqDispatcher, "geneva_drive/dispatchers/sidekiq_dispatcher"

  # Jobs
  autoload :StepExecutionLookup, "geneva_drive/jobs/step_execution_lookup"
  autoload :PerformStepJob, "geneva_drive/jobs/perform_step_job"
  autoload :HousekeepingJob, "geneva_drive/jobs/housekeeping_job"
  autoload :SidekiqPerformStepJob, "geneva_drive/jobs/sidekiq_perform_step_job"
  autoload :SidekiqHousekeepingJob, "geneva_drive/jobs/sidekiq_housekeeping_job"

  class << self
    # How long to keep completed workflows before cleanup.
    # Set to nil to disable automatic cleanup.
    # @return [ActiveSupport::Duration, nil]
    attr_accessor :delete_completed_workflows_after

    # How long a step execution can be in "in_progress" state before being
    # considered stuck and eligible for recovery.
    # @return [ActiveSupport::Duration]
    attr_accessor :stuck_in_progress_threshold

    # How long a step execution can be past its scheduled_for time while
    # still in "scheduled" state before being considered stuck.
    # @return [ActiveSupport::Duration]
    attr_accessor :stuck_scheduled_threshold

    # Maximum number of workflows to process in a single housekeeping run.
    # Prevents runaway processing if there's a large backlog.
    # @return [Integer]
    attr_accessor :housekeeping_batch_size

    # Default recovery action for stuck step executions.
    # Can be :reattempt or :cancel
    # @return [Symbol]
    attr_accessor :stuck_recovery_action

    # Maximum size in bytes of a resumable step cursor once serialized to
    # JSON. The cursor is meant to be a compact position marker (an id, a
    # page number, a pagination token) - not a payload. It is rewritten on
    # every checkpoint and copied to every successor execution, so an
    # oversized cursor multiplies write load and row size. Exceeding the
    # limit raises CursorTooLargeError from set!/checkpoint!.
    # Set to nil to disable the check.
    # @return [Integer, nil]
    attr_accessor :max_cursor_size

    # Maximum size in bytes of a signal payload once serialized to JSON.
    # A payload describes an event - an order id, an amount, a decision -
    # not the data the step is going to work on. Exceeding the limit raises
    # SignalPayloadTooLargeError from Workflow#signal!, before anything is
    # persisted. Set to nil to disable the check.
    # @return [Integer, nil]
    attr_accessor :max_signal_payload_size

    # How long a step execution may sit in the "waiting" state before
    # housekeeping counts it in the `geneva_drive.waiting_overdue` gauge.
    # Waiting indefinitely is legitimate, so this is not a timeout - it is
    # the floor that keeps a stalled rendezvous from being silent.
    # Set to nil to disable the gauge.
    # @return [ActiveSupport::Duration, nil]
    attr_accessor :waiting_visibility_threshold

    # Whether to defer job enqueueing to after the database transaction commits.
    # When true (the default in non-test environments), jobs are enqueued inside
    # an `after_all_transactions_commit` callback to ensure the step execution
    # record is visible to the job worker.
    #
    # When false (the default in test environments), jobs are enqueued immediately.
    # This is necessary for transactional tests (especially with SQLite) where the
    # outermost test transaction never commits, causing after_commit callbacks to
    # misbehave or not fire at all.
    #
    # @return [Boolean]
    attr_accessor :enqueue_after_commit

    # Temporarily enables inline job enqueueing for the duration of the block.
    # Jobs will be enqueued immediately instead of waiting for transaction commit.
    #
    # ## When to use this
    #
    # This method is useful when creating multiple workflows inside a bulk
    # enqueueing context (e.g., BulkEnqueue.in_bulk). Normally, GenevaDrive
    # defers job enqueueing to `after_all_transactions_commit` callbacks.
    # However, these callbacks fire *after* the bulk enqueue block ends and
    # clears its buffer, causing jobs to be enqueued individually instead of
    # in bulk.
    #
    # ## Requirements
    #
    # **Only use this if you have a co-committing, database-backed ActiveJob
    # adapter** (such as SolidQueue, GoodJob, or Gouda) running on the same
    # database as your application models. With such adapters, the job INSERT
    # and the workflow/step_execution records are written in the same database
    # transaction, guaranteeing atomicity without needing `after_commit` deferral.
    #
    # If you use a non-transactional queue adapter (Redis-based Sidekiq, Resque,
    # etc.), do NOT use this method in production — jobs may be enqueued before
    # their associated records are visible, causing "record not found" errors.
    #
    # ## Thread safety
    #
    # Uses a thread-local flag that won't affect other threads or requests.
    # Safe to use in multi-threaded web servers (Puma, etc.).
    #
    # @yield the block to execute with immediate (inline) job enqueueing
    # @return [Object] the result of the block
    #
    # @example Create workflows in bulk with BulkEnqueue
    #   BulkEnqueue.in_bulk do
    #     GenevaDrive.with_inline_enqueue do
    #       drafts.each do |draft|
    #         DeliverBriefWorkflow.create!(hero: draft)
    #       end
    #     end
    #   end
    #
    # @example Batch workflow creation without bulk enqueue helper
    #   GenevaDrive.with_inline_enqueue do
    #     User.pending_onboarding.find_each do |user|
    #       OnboardingWorkflow.create!(hero: user)
    #     end
    #   end
    #
    # @see #enqueue_after_commit
    def with_inline_enqueue
      previous = Thread.current[:geneva_drive_inline_enqueue]
      Thread.current[:geneva_drive_inline_enqueue] = true
      yield
    ensure
      Thread.current[:geneva_drive_inline_enqueue] = previous
    end

    # Turns "this step execution should run" into a job: `:active_job` (the
    # default, see ActiveJobDispatcher) or `:sidekiq` (see SidekiqDispatcher).
    # Set it in an initializer, before any workflow class loads, since step
    # job options are validated against it when a workflow class is defined.
    #
    # @example Run step jobs as native Sidekiq jobs
    #   GenevaDrive.dispatcher = :sidekiq
    #
    # @return [#enqueue_step, #validate_job_options!]
    def dispatcher
      @dispatcher ||= GenevaDrive::ActiveJobDispatcher.new
    end

    # @param value [Symbol, #enqueue_step] `:active_job`, `:sidekiq`, or a
    #   dispatcher object
    # @return [void]
    # @raise [ArgumentError] for anything else
    def dispatcher=(value)
      @dispatcher = case value
      when :active_job
        GenevaDrive::ActiveJobDispatcher.new
      when :sidekiq
        GenevaDrive::SidekiqDispatcher.new
      else
        unless value.respond_to?(:enqueue_step) && value.respond_to?(:validate_job_options!)
          raise ArgumentError,
            "GenevaDrive.dispatcher must be :active_job, :sidekiq, or an object responding to " \
            "enqueue_step and validate_job_options! (got #{value.inspect})"
        end
        value
      end
    end

    # Tells resumable steps running in this process to hand off at their next
    # iteration boundary. Wired to Sidekiq's :quiet event by the engine, which
    # fires on TSTP and at the start of every shutdown. Process-wide, unlike
    # the thread-local flag the executor also honours.
    #
    # @return [void]
    # @api private
    def request_exit!
      @exit_requested = true
    end

    # @return [Boolean] whether the host process asked running work to stop
    # @api private
    def exit_requested?
      @exit_requested == true
    end

    # @return [void]
    # @api private
    def reset_exit_request!
      @exit_requested = false
    end

    # Creates the MongoDB indexes for all GenevaDrive collections - the
    # replacement for the SQL install migrations. Call from a deploy task
    # (`rake geneva_drive:create_indexes`) or from test setup. Referencing
    # the model classes loads the Mongoid backend if it is not loaded yet.
    #
    # @return [void]
    def create_indexes!
      [GenevaDrive::MongoidWorkflow, GenevaDrive::MongoidStepExecution, GenevaDrive::MongoidSignal].each(&:create_indexes)
    end

    # Whether the Mongoid backend has been loaded - via
    # `require "geneva_drive/mongoid"` or by referencing one of its constants.
    #
    # @return [Boolean]
    # @api private
    def mongoid_backend_loaded?
      @mongoid_backend_loaded == true
    end

    # Marks the Mongoid backend as loaded. Called by geneva_drive/mongoid.rb.
    #
    # @return [void]
    # @api private
    def mongoid_backend_loaded!
      @mongoid_backend_loaded = true
    end

    # The workflow base classes of every loaded persistence backend. The
    # ActiveRecord backend counts as loaded whenever ActiveRecord itself is;
    # the Mongoid backend once `require "geneva_drive/mongoid"` ran.
    #
    # @return [Array<Class>]
    # @api private
    def workflow_backends
      backends = []
      backends << GenevaDrive::Workflow if defined?(::ActiveRecord::Base)
      backends << GenevaDrive::MongoidWorkflow if mongoid_backend_loaded?
      backends
    end

    # The step execution class name a job for the given workflow class must
    # carry, or nil for the default (ActiveRecord) backend - so ActiveRecord
    # jobs keep their one-argument form.
    #
    # @param workflow_class_name [String, nil]
    # @return [String, nil]
    # @api private
    def step_execution_class_name_for(workflow_class_name)
      return nil if workflow_class_name.nil?

      workflow_class = workflow_class_name.safe_constantize
      return nil unless workflow_class.respond_to?(:step_execution_class)

      name = workflow_class.step_execution_class.name
      (name == "GenevaDrive::StepExecution") ? nil : name
    end

    # Returns true if job enqueueing should be deferred to after transaction commit.
    #
    # On the Mongoid backend the deferral inside any open transaction is
    # owned by the transaction itself (the workflow document lock's queue, or
    # the caller's session queue) and is mandatory regardless of this flag -
    # that is what keeps a rolled-back transition from enqueueing. There,
    # this flag (and with_inline_enqueue) only governs behavior outside any
    # transaction, where there is nothing to defer to and the callback runs
    # immediately either way.
    #
    # @return [Boolean]
    # @api private
    def enqueues_deferred?
      return false if Thread.current[:geneva_drive_inline_enqueue]
      enqueue_after_commit
    end
  end

  # Set default configuration values
  self.delete_completed_workflows_after = 30.days
  self.stuck_in_progress_threshold = 1.hour
  self.stuck_scheduled_threshold = 15.minutes
  self.housekeeping_batch_size = 1000
  self.stuck_recovery_action = :reattempt
  self.max_cursor_size = 128 * 1024
  self.max_signal_payload_size = 128 * 1024
  self.waiting_visibility_threshold = 7.days
  self.enqueue_after_commit = !Rails.env.test?
end
