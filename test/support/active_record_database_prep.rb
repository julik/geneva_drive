# frozen_string_literal: true

# Brings the dummy app's ActiveRecord database in line with the migrations the
# install generator produces, recreating it from scratch whenever it has
# drifted. Shared by test/test_helper.rb (the ActiveRecord suite) and
# test/dual_helper.rb (the dual-backend suite); call after the dummy app's
# environment is loaded.
#
# Rebuilding rather than migrating forward is deliberate. The generated
# migrations are gitignored and get fresh timestamps every time they are
# regenerated, so a database left behind by an earlier generation records
# versions that no longer exist on disk: every migration reads as pending, and
# replaying them onto the existing tables just fails on "table already exists".
module GenevaDriveTestSupport
  def self.prepare_active_record_database!
    ActiveRecord::Migrator.migrations_paths = [File.expand_path("../dummy/db/migrate", __dir__)]
    ActiveRecord::Migrator.migrations_paths << File.expand_path("../../db/migrate", __dir__)

    dummy_root = File.expand_path("../dummy", __dir__)
    db_config = ActiveRecord::Base.connection_db_config
    # Adapter-specific, and deliberately so - see the comment in the dummy app's
    # config/database.yml. Ask Rails for the path rather than rebuilding it here.
    schema_file = ActiveRecord::Tasks::DatabaseTasks.schema_dump_path(db_config)

    # The generator is the single source of truth for migrations. Force the
    # ActiveRecord flavor explicitly: in dual mode the dummy loads Mongoid too,
    # whose railtie sets Rails' default generator orm to :mongoid - without
    # --orm=active_record the generator would write the Mongoid initializer and
    # no migrations, leaving the AR tables this prep exists to create absent.
    if Dir.glob("#{dummy_root}/db/migrate/*geneva_drive*.rb").empty?
      puts "Generating GenevaDrive migrations..."
      Dir.chdir(dummy_root) do
        system("bin/rails", "generate", "geneva_drive:install", "--orm=active_record", "--skip") || abort("Failed to generate migrations")
      end
    end

    on_disk = Dir.glob("#{dummy_root}/db/migrate/*.rb").map { |path| File.basename(path)[/\A\d+/] }
    applied = begin
      ActiveRecord::Base.connection.select_values("SELECT version FROM schema_migrations").map(&:to_s)
    rescue
      [] # No database, or no schema_migrations in it yet
    end

    if (on_disk - applied).any? || !File.exist?(schema_file)
      puts "Recreating the #{db_config.adapter} test database..."
      # db:migrate seeds an empty database from the schema dump before applying
      # anything, so the outdated dump has to go first - otherwise it recreates
      # exactly the tables the migrations are about to create.
      File.delete(schema_file) if File.exist?(schema_file)
      # bin/rails cannot drop a database this process still holds a connection to.
      ActiveRecord::Base.connection_handler.clear_all_connections!
      Dir.chdir(dummy_root) do
        # One bin/rails per task, deliberately. Asking a single process to drop,
        # recreate and migrate carries its column cache across the drop, and the
        # schema it then dumps silently loses column defaults.
        system("bin/rails", "db:drop") || abort("Failed to drop the test database")
        system("bin/rails", "db:prepare") || abort("Failed to recreate the test database")
      end
    end
  end
end
