# frozen_string_literal: true

module OpenTelemetry
  module Instrumentation
    module Firestore
      # Registers the instrumentation so the SDK can find it via c.use or c.use_all.
      # Subclassing Base adds it to the registry (see Base.inherited).
      class Instrumentation < OpenTelemetry::Instrumentation::Base
        MINIMUM_VERSION = Gem::Version.new('2.13.0')

        present { defined?(::Google::Cloud::Firestore::Service) }
        compatible do
          defined?(::Google::Cloud::Firestore::VERSION) &&
            Gem::Version.new(::Google::Cloud::Firestore::VERSION) >= MINIMUM_VERSION
        end

        install do |_config|
          require_relative 'patches'
          Patches.apply
        end

        option :peer_service,          default: nil,   validate: :string
        option :record_document_paths, default: false, validate: :boolean
      end
    end
  end
end
