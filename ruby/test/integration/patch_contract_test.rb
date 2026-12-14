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

  describe 'attribute helpers' do
    it 'finds AggregateQuery exposing its underlying query' do
      _(Google::Cloud::Firestore::AggregateQuery.method_defined?(:query)).must_equal true
    end
  end
end
