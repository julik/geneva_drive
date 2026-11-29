# frozen_string_literal: true

# The test helper for the dual-backend suite (test/dual_backend/**): the
# regular ActiveRecord boot of the dummy app PLUS Mongoid configured against
# the same MongoDB replica set the Mongoid suite uses - both persistence
# backends active in one process. Every file in that tree guards itself with
# `return unless ENV["GENEVA_DRIVE_ORM"] == "dual"` before requiring this, so
# run it through the rake task that sets the environment up:
#
#   bundle exec rake test:dual
#
# or, for a single file:
#
#   GENEVA_DRIVE_ORM=dual bundle exec ruby -Itest test/dual_backend/dual_backend_test.rb
#
# The dummy app boots rails/all (ActiveRecord on whatever DATABASE_URL
# selects, SQLite by default) and runs Mongoid.load! - but deliberately does
# NOT `require "geneva_drive/mongoid"`: the Mongoid backend must load lazily
# the first time one of its constants is referenced.

# Configure Rails Environment
ENV["RAILS_ENV"] = "test"

require_relative "dummy/config/environment"
require "support/active_record_database_prep"
require "rails/test_help"

# The ActiveRecord side: same database prep as the main suite.
unless defined?(GENEVA_DRIVE_TEST_DB_PREPARED)
  GENEVA_DRIVE_TEST_DB_PREPARED = true
  GenevaDriveTestSupport.prepare_active_record_database!

  # The Mongoid side: collections appear on first write, the indexes (which
  # carry the uniqueness guarantees) are created once per test process. This
  # is also the first reference to the Mongoid backend's constants, so it
  # exercises the autoload for the whole suite.
  begin
    GenevaDrive.create_indexes!
    MongoUser.create_indexes
  rescue Mongo::Error::NoServerAvailable
    abort <<~MSG
      Could not reach MongoDB. The dual-backend suite needs a replica set, e.g.:

        docker run -d --name gd-mongo -p 27017:27017 mongo:8 --replSet rs0
        docker exec gd-mongo mongosh --quiet --eval 'rs.initiate()'

      Point GENEVA_DRIVE_MONGODB_URL at it if it is not on localhost:27017.
    MSG
  end
end

# Test helper methods
class ActiveSupport::TestCase
  # MongoDB documents live outside the SQL transaction, and several dual
  # tests need real commits (after_all_transactions_commit only fires on
  # them) - so no transactional tests, and the per-test purge below is the
  # isolation. That also rules out parallel workers: they would share one
  # MongoDB database and wipe each other's documents.
  self.use_transactional_tests = false

  # Start every test from empty tables and collections on both backends.
  setup do
    GenevaDrive::StepExecution.delete_all
    GenevaDrive::Signal.delete_all
    GenevaDrive::Workflow.delete_all
    User.delete_all

    GenevaDrive::MongoidStepExecution.collection.delete_many({})
    GenevaDrive::MongoidSignal.collection.delete_many({})
    GenevaDrive::MongoidWorkflow.collection.delete_many({})
    MongoUser.collection.delete_many({})

    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
  end

  # Helper to create an ActiveRecord test user
  def create_user(attrs = {})
    User.create!({email: "test@example.com", name: "Test User"}.merge(attrs))
  end

  # Helper to create a Mongoid test user
  def create_mongo_user(attrs = {})
    MongoUser.create!({email: "mongo@example.com", name: "Mongo User"}.merge(attrs))
  end

  # Helper to run all pending jobs synchronously. The adapter stores the
  # serialized arguments; running them back through ActiveJob's argument
  # deserialization is what turns a serialized BSON::ObjectId back into an
  # ObjectId (and is a no-op for the ActiveRecord integer ids).
  def perform_enqueued_jobs_now
    while (job = ActiveJob::Base.queue_adapter.enqueued_jobs.shift)
      job[:job].perform_now(*ActiveJob::Arguments.deserialize(job[:args]))
    end
  end
end
