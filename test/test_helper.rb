# frozen_string_literal: true

# Configure Rails Environment
ENV["RAILS_ENV"] = "test"

require_relative "../test/dummy/config/environment"
require "support/active_record_database_prep"

# Bring the dummy app's database in line with the generated migrations - see
# test/support/active_record_database_prep.rb (shared with the dual suite).
unless defined?(GENEVA_DRIVE_TEST_DB_PREPARED)
  GENEVA_DRIVE_TEST_DB_PREPARED = true
  GenevaDriveTestSupport.prepare_active_record_database!
end

require "rails/test_help"

# Load fixtures from the engine
if ActiveSupport::TestCase.respond_to?(:fixture_paths=)
  ActiveSupport::TestCase.fixture_paths = [File.expand_path("fixtures", __dir__)]
  ActionDispatch::IntegrationTest.fixture_paths = ActiveSupport::TestCase.fixture_paths
  ActiveSupport::TestCase.file_fixture_path = File.expand_path("fixtures", __dir__) + "/files"
  ActiveSupport::TestCase.fixtures :all
end

# Rails 8.1 clears Active Record's connections before forking the parallel test
# workers. 7.2 and 8.0 fork with them still open, and a libpq connection
# inherited across the fork takes the child down with a segfault in
# PG::Connection#connect_start as it opens its own - a race, so it only bites
# some of the time, which makes it maddening rather than merely broken. Where
# upstream has no pre-fork hook to register on, wrap the fork point itself.
unless ActiveSupport::Testing::Parallelization.respond_to?(:before_fork_hook)
  ActiveSupport::Testing::Parallelization.prepend(Module.new do
    def start
      ActiveRecord::Base.connection_handler.clear_all_connections!
      super
    end
  end)
end

# Test helper methods
class ActiveSupport::TestCase
  # Run tests in parallel with specified workers
  parallelize(workers: :number_of_processors)

  # Reset the metadata column detection cache before each test so that
  # stubs in one test don't poison the cache for subsequent tests in the
  # same parallel process.
  setup do
    GenevaDrive::StepExecution.reset_metadata_column_cache!
    GenevaDrive::StepExecution.reset_resumable_columns_cache!
    GenevaDrive::StepExecution.reset_signal_columns_cache!
    GenevaDrive::Signal.reset_table_available_cache!
    GenevaDrive::Workflow.reset_metadata_column_cache!
  end

  # Helper to create a test user
  def create_user(attrs = {})
    User.create!({email: "test@example.com", name: "Test User"}.merge(attrs))
  end

  # Helper to run all pending jobs synchronously
  def perform_enqueued_jobs_now
    while (job = ActiveJob::Base.queue_adapter.enqueued_jobs.shift)
      job[:job].perform_now(*job[:args])
    end
  end
end
