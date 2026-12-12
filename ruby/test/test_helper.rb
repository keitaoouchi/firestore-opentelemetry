# frozen_string_literal: true

require 'bundler/setup'
require 'minitest/autorun'
require 'opentelemetry/sdk'

require_relative 'support/fake_firestore'
require 'firestore-opentelemetry'

EXPORTER = OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new
OpenTelemetry::SDK.configure do |c|
  c.logger = Logger.new(File::NULL)
  c.add_span_processor(OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(EXPORTER))
end

module SpanHelpers
  def spans = EXPORTER.finished_spans
  def span(name) = spans.find { |s| s.name == name } || flunk("span #{name} not found in #{spans.map(&:name)}")
  def child_of?(child, parent) = child.parent_span_id == parent.span_id
end
