# frozen_string_literal: true

# Helper for integration tests that run the real google-cloud-firestore against the emulator.
# The real gem defines the same constants as test/support/fake_firestore.rb, so these
# tests run in a separate process from the unit tests.
#   FIRESTORE_EMULATOR_HOST=127.0.0.1:8086 bundle exec rake test:integration

require 'bundler/setup'
require 'minitest/autorun'
require 'securerandom'
require 'opentelemetry/sdk'
require 'google/cloud/firestore'
require 'google/cloud/firestore/v1'
require 'grpc'
require 'firestore-opentelemetry'

abort 'FIRESTORE_EMULATOR_HOST is not set' unless ENV['FIRESTORE_EMULATOR_HOST']

# The emulator rejects "admin" RPCs (ListCollectionIds, ListDocuments, BatchWrite)
# unless the request carries `Authorization: Bearer owner`. google-cloud-firestore
# sends no credentials in emulator mode, so add the header with a gRPC interceptor.
class EmulatorOwnerAuth < GRPC::ClientInterceptor
  %i[request_response client_streamer server_streamer bidi_streamer].each do |kind|
    define_method(kind) do |metadata:, **, &block|
      metadata['authorization'] = 'Bearer owner'
      block.call
    end
  end
end
Google::Cloud::Firestore::V1::Firestore::Client.configure do |config|
  config.interceptors = [EmulatorOwnerAuth.new]
end

EXPORTER = OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new
OpenTelemetry::SDK.configure do |c|
  c.logger = Logger.new(File::NULL)
  c.add_span_processor(OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(EXPORTER))
  c.use 'OpenTelemetry::Instrumentation::Firestore'
end

module IntegrationHelpers
  def spans = EXPORTER.finished_spans
  def span_names = spans.map(&:name)
  def span(name) = spans.find { |s| s.name == name } || flunk("span #{name} not found in #{span_names}")
  def child_of?(child, parent) = child.parent_span_id == parent.span_id

  def db
    @db ||= Google::Cloud::Firestore.new(project_id: 'demo-project', emulator_host: ENV.fetch('FIRESTORE_EMULATOR_HOST'))
  end

  # A fresh collection per test keeps emulator data from leaking between tests.
  def collection = @collection ||= "it-#{SecureRandom.hex(4)}"
end
