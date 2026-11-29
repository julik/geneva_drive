# frozen_string_literal: true

require "test_helper"

# The Mongoid backend's constants are wired up with `autoload` on the
# GenevaDrive module, and the mongoid gem is a soft dependency. An app
# without the gem that touches GenevaDrive::MongoidWorkflow anyway must get
# an actionable LoadError - not a bare "cannot load such file -- mongoid".
#
# The test bundle does carry mongoid, so the subprocess simulates its absence
# honestly at the `require` level: it removes the gem's lib directories from
# $LOAD_PATH before the constant reference, which makes `require "mongoid"`
# inside geneva_drive/mongoid.rb raise the real LoadError that an
# un-bundled gem would.
class MongoidAutoloadErrorTest < ActiveSupport::TestCase
  test "referencing a Mongoid backend constant without the mongoid gem raises an actionable LoadError" do
    script = <<~RUBY
      require "rails"
      require "geneva_drive"
      # In a bundle without mongoid the LoadError happens naturally; in one
      # with it, strip the gem off the load path to simulate its absence.
      mongoid_paths = Gem.loaded_specs["mongoid"]&.full_require_paths.to_a
      $LOAD_PATH.reject! { |path| mongoid_paths.include?(path) }
      begin
        GenevaDrive::MongoidWorkflow
        raise "expected a LoadError, got none"
      rescue LoadError => e
        raise "unhelpful message: \#{e.message}" unless e.message.include?("mongoid gem")
        raise "no remedy in message: \#{e.message}" unless e.message.include?('Add `gem "mongoid"` to your Gemfile')
        print "ACTIONABLE-LOADERROR"
      end
    RUBY

    output = IO.popen(["bundle", "exec", "ruby", "-e", script], err: [:child, :out], &:read)

    assert $?.success?, "subprocess failed: #{output}"
    assert_includes output, "ACTIONABLE-LOADERROR"
  end
end
