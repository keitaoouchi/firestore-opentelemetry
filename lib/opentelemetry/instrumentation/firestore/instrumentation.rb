# frozen_string_literal: true

module OpenTelemetry
  module Instrumentation
    module Firestore
      # SDK から c.use / c.use_all で見つけてもらうための登録クラス。
      # Base を継承した時点でレジストリに登録される（Base.inherited）。
      class Instrumentation < OpenTelemetry::Instrumentation::Base
        MINIMUM_VERSION = Gem::Version.new('2.0.0')

        present { defined?(::Google::Cloud::Firestore::Service) }
        compatible { Gem::Version.new(::Google::Cloud::Firestore::VERSION) >= MINIMUM_VERSION }

        install do |_config|
          require_relative 'patches'
          Patches.apply
        end

        option :rpc_spans,             default: :span, validate: %i[span event]
        option :peer_service,          default: nil,   validate: :string
        option :record_document_paths, default: false, validate: :boolean
      end
    end
  end
end
