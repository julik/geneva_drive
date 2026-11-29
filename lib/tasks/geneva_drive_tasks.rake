# frozen_string_literal: true

namespace :geneva_drive do
  desc "Run housekeeping to clean up old workflows and recover stuck executions"
  task housekeeping: :environment do
    result = GenevaDrive::HousekeepingJob.perform_now
    puts "Housekeeping completed: #{result}"
  end

  desc "Create the MongoDB indexes for the GenevaDrive collections (Mongoid backend)"
  task create_indexes: :environment do
    # Loads the Mongoid backend on first reference; raises an actionable
    # LoadError when the mongoid gem is not in the bundle.
    GenevaDrive.create_indexes!
    puts "GenevaDrive indexes created"
  end
end
