# frozen_string_literal: true

# The entry point for the Mongoid (MongoDB) backend. Loads
# {GenevaDrive::MongoidWorkflow}, {GenevaDrive::MongoidStepExecution} and
# {GenevaDrive::MongoidSignal}, the document lock and the ActiveJob
# BSON::ObjectId serializer.
#
# There is no need to require this file by hand: referencing any of the
# backend's constants loads it through the `autoload` entries on the
# GenevaDrive module. An explicit
#
#   # config/initializers/geneva_drive.rb
#   require "geneva_drive/mongoid"
#
# keeps working (and is idempotent). Every side effect in this file is
# written to work whenever it runs - during app boot or lazily after the
# app is fully initialized. The mongoid gem is a soft dependency - add it
# to your Gemfile.
#
# A MongoDB **replica set** (single-node is fine) with majority write concern
# is a hard requirement; never connect with `directConnection=true`.

begin
  require "mongoid"
rescue LoadError => e
  raise LoadError,
    "geneva_drive/mongoid needs the mongoid gem (>= 8, < 10), which is not a " \
    "hard dependency of geneva_drive. Add `gem \"mongoid\"` to your Gemfile. (#{e.message})"
end

require "active_job"
require "geneva_drive"
require "geneva_drive/document_lock"
require "geneva_drive/enum_field"
require "geneva_drive/mongoid_metadata_accessor"
require "geneva_drive/mongoid_workflow"
require "geneva_drive/mongoid_step_execution"
require "geneva_drive/mongoid_signal"

# Makes BSON::ObjectId survive the ActiveJob serialization that cursor
# values and signal payloads go through.
class GenevaDrive::ObjectIdSerializer < ActiveJob::Serializers::ObjectSerializer
  def klass
    BSON::ObjectId
  end

  def serialize(object_id)
    super("value" => object_id.to_s)
  end

  def deserialize(hash)
    BSON::ObjectId.from_string(hash["value"])
  end
end

# BSON::ObjectId values pass through ActiveJob serialization in resumable
# step cursors and signal payloads; teach ActiveJob about them whenever it is
# (or gets) loaded. When this file loads lazily - the constant gets referenced
# after the app is up - active_job is long loaded and this registers right here.
ActiveSupport.on_load(:active_job) do
  ActiveJob::Serializers.add_serializers(GenevaDrive::ObjectIdSerializer)
end

# Mongoid's railtie registers its own BSON::ObjectId serializer, which
# serializes to a plain String - one-way, since a plain String is never
# dispatched back through a deserializer. Ours round-trips (cursor values and
# signal payloads must come back as ObjectIds), and ActiveJob's serializer
# index is last-registered-wins per class, so ours must land after Mongoid's.
#
# - Loaded after the app is initialized (lazy autoload): Mongoid's railtie
#   hook already ran, and the immediate registration above landed after it.
#   Nothing more to do.
# - Loaded during boot (an initializer, or an eager-loaded constant
#   reference): Mongoid's railtie hook may still be pending, so re-register
#   once the app has finished booting.
if defined?(Rails) && Rails.respond_to?(:application) && Rails.application && !Rails.application.initialized?
  Rails.application.config.after_initialize do
    ActiveSupport.on_load(:active_job) do
      ActiveJob::Serializers.add_serializers(GenevaDrive::ObjectIdSerializer)
    end
  end
end

# The two prepends below are pure module insertions: Module#prepend is a
# no-op when the module is already in the ancestry, so they are safe at any
# load moment and under repeated loads.

# Install the removed-subclass fallback (see MongoidWorkflow::FactoryFallback).
Mongoid::Factory.singleton_class.prepend(GenevaDrive::MongoidWorkflow::FactoryFallback)

# Fire after-commit callbacks queued on caller-owned transactions at the
# caller's commit (and drop them on abort) - see DocumentLock::SessionAfterCommit.
Mongo::Session.prepend(GenevaDrive::DocumentLock::SessionAfterCommit)

GenevaDrive.mongoid_backend_loaded!
