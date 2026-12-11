# frozen_string_literal: true

require_relative 'integration_helper'

# 上流の変更でパッチが静かに外れることを検出する契約テスト。
# Patch DSL の traced_methods（計装対象の宣言）と、本物の gem のクラスを突き合わせる。
describe 'パッチ面の契約' do
  patches = OpenTelemetry::Instrumentation::Firestore::Patches

  patches.constants.each do |name|
    patch = patches.const_get(name)
    target = Google::Cloud::Firestore.const_get(name)

    describe target.name do
      it '宣言したメソッドが、上流にまだ存在する' do
        patch.traced_methods.each_key do |method_name|
          defined = target.method_defined?(method_name) || target.private_method_defined?(method_name)
          _(defined).must_equal true, "#{target}##{method_name} is gone upstream"
        end
      end

      it '宣言したメソッドの別名が、上流で増えていない' do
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
end
