# frozen_string_literal: true

require_relative 'integration_helper'

# Contract tests that catch upstream changes silently detaching a patch.
# They compare each patch's traced_methods with the real gem's classes.
describe 'patch contract' do
  patches = OpenTelemetry::Instrumentation::Firestore::Patches

  patches::DECLARATIVE.each do |name|
    patch = patches.const_get(name)
    target = Google::Cloud::Firestore.const_get(name)

    describe target.name do
      it 'finds every declared method upstream' do
        patch.traced_methods.each_key do |method_name|
          method = target.instance_method(method_name)
          _(method.owner).must_equal patch
          _(method.super_method).wont_be_nil "#{target}##{method_name} is gone upstream"
        end
      end

      it 'finds no upstream alias that bypasses the instrumentation' do
        traced = patch.traced_methods.keys
        all_methods = target.instance_methods(false) + target.private_instance_methods(false)
        untraced_aliases = all_methods.select do |m|
          original = target.instance_method(m).original_name
          original != m && traced.include?(original) && !traced.include?(m)
        end
        _(untraced_aliases).must_be_empty "aliases bypassing instrumentation: #{untraced_aliases}"
      end
    end
  end

  describe 'hand-written patches' do
    firestore = Google::Cloud::Firestore

    it 'finds Transaction.from_client taking the client positionally' do
      method = firestore::Transaction.method(:from_client)
      _(method.owner).must_equal patches::TransactionRetry
      _(method.super_method).wont_be_nil
      _(method.super_method.parameters.first).must_equal %i[req client]
    end

    it 'finds Client#transaction accepting max_retries:' do
      method = firestore::Client.instance_method(:transaction)
      _(method.super_method.parameters).must_include %i[key max_retries]
    end

    it 'finds AggregateQuery exposing its underlying query' do
      _(firestore::AggregateQuery.method_defined?(:query)).must_equal true
    end

    it 'finds BulkWriterOperation#initialize taking (write, retries)' do
      method = firestore::BulkWriterOperation.instance_method(:initialize)
      _(method.owner).must_equal patches::BulkWriterOperation
      _(method.super_method).wont_be_nil
      _(method.super_method.parameters).must_equal [%i[req write], %i[req retries]]
    end

    it 'finds BulkCommitBatch exposing its operations and keeping the service in @service' do
      method = firestore::BulkCommitBatch.instance_method(:commit)
      _(method.owner).must_equal patches::BulkCommitBatch
      _(method.super_method).wont_be_nil
      batch = firestore::BulkCommitBatch.new(:service, [])
      _(batch.operations).must_equal []
      _(batch.instance_variable_get(:@service)).must_equal :service
    end
  end
end
