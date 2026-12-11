# frozen_string_literal: true

# 本物の google-cloud-firestore をエミュレータに当てる統合テスト用の helper。
# 偽物（test/support/fake_firestore.rb）と同じ定数を定義するため、単体テストとは別プロセスで動かす。
#   FIRESTORE_EMULATOR_HOST=127.0.0.1:8086 bundle exec rake test:integration

require 'bundler/setup'
require 'minitest/autorun'
require 'securerandom'
require 'opentelemetry/sdk'
require 'google/cloud/firestore'
require 'firestore-opentelemetry'

abort 'FIRESTORE_EMULATOR_HOST is not set' unless ENV['FIRESTORE_EMULATOR_HOST']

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

  # テストごとに別のコレクションを使い、エミュレータ上のデータが干渉しないようにする。
  def collection = @collection ||= "it-#{SecureRandom.hex(4)}"
end
