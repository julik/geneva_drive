# frozen_string_literal: true

# Mongoid tests run only under `rake test:mongoid`, which boots the dummy app
# against MongoDB (GENEVA_DRIVE_ORM=mongoid) - see test/mongoid_helper.rb
return unless ENV["GENEVA_DRIVE_ORM"] == "mongoid"
require "mongoid_helper"

# The Mongoid backend loads lazily: referencing GenevaDrive::MongoidWorkflow
# (or any of the backend's constants) must pull in geneva_drive/mongoid via
# the `autoload` entries on the GenevaDrive module - no explicit
# `require "geneva_drive/mongoid"` needed. The running test process has the
# backend loaded already, so the proof runs in a bare subprocess.
class MongoidAutoloadTest < ActiveSupport::TestCase
  test "referencing GenevaDrive::MongoidWorkflow loads the Mongoid backend lazily" do
    script = <<~RUBY
      require "rails"
      require "geneva_drive"
      raise "backend loaded too early" if GenevaDrive.mongoid_backend_loaded?
      raise "mongoid required too early" if defined?(::Mongoid)
      klass = GenevaDrive::MongoidWorkflow
      raise "constant is not a class" unless klass.is_a?(Class)
      raise "backend not marked loaded" unless GenevaDrive.mongoid_backend_loaded?
      raise "signal constant broken" unless GenevaDrive::MongoidSignal.is_a?(Class)
      # The load-time side effects must have run too.
      raise "serializer missing" unless defined?(GenevaDrive::ObjectIdSerializer)
      raise "session prepend missing" unless Mongo::Session.ancestors.include?(GenevaDrive::DocumentLock::SessionAfterCommit)
      raise "factory fallback missing" unless Mongoid::Factory.singleton_class.ancestors.include?(GenevaDrive::MongoidWorkflow::FactoryFallback)
      print "LAZY-LOAD-OK"
    RUBY

    output = IO.popen(["bundle", "exec", "ruby", "-e", script], err: [:child, :out], &:read)

    assert $?.success?, "subprocess failed: #{output}"
    assert_includes output, "LAZY-LOAD-OK"
  end

  test "an explicit require of geneva_drive/mongoid is still idempotent with the autoload" do
    # This process loaded the backend through the dummy app already;
    # a second explicit require must be a no-op.
    assert_equal false, require("geneva_drive/mongoid")
    assert GenevaDrive.mongoid_backend_loaded?
  end
end
