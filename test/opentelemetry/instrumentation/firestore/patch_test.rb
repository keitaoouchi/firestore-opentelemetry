# frozen_string_literal: true

require 'test_helper'

# Patch is a DSL for declaring which methods to wrap and under which span name.
# It handles aliases and lazy Enumerators once, so individual patches don't have to.
describe OpenTelemetry::Instrumentation::Firestore::Patch do
  include SpanHelpers

  let(:target) do
    Class.new do
      attr_reader :client

      def initialize = @client = Google::Cloud::Firestore::Client.new
      def fetch(id, consistent: false) = [id, consistent]

      def each_item
        return enum_for(:each_item) unless block_given?

        yield :a
        yield :b
      end
      alias_method :items, :each_item
    end
  end

  let(:patch) do
    Module.new do
      extend OpenTelemetry::Instrumentation::Firestore::Patch

      traces :fetch, as: 'Thing.Fetch'
      traces :each_item, :items, as: 'Thing.Items', lazy: true, counts: 'gcp.firestore.doc_count'
    end
  end

  before do
    EXPORTER.reset
    OpenTelemetry::Instrumentation::Firestore::Instrumentation.instance.install({})
    target.prepend(patch)
  end

  it 'passes arguments, keyword arguments and return values through unchanged' do
    _(target.new.fetch(1, consistent: true)).must_equal [1, true]
    _(spans.map(&:name)).must_equal ['Thing.Fetch']
  end

  it 'counts yielded elements into an attribute' do
    _(target.new.items.to_a).must_equal %i[a b]
    _(span('Thing.Items').attributes['gcp.firestore.doc_count']).must_equal 2
  end

  it 'finishes the span when iteration stops early' do
    _(target.new.items.first).must_equal :a
    _(spans.map(&:name)).must_equal ['Thing.Items']
  end

  it 'exposes its declarations for introspection' do
    _(patch.traced_methods).must_equal(
      fetch: 'Thing.Fetch', each_item: 'Thing.Items', items: 'Thing.Items'
    )
  end
end
