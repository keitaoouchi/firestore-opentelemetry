# frozen_string_literal: true

require 'opentelemetry'
require 'opentelemetry-instrumentation-base'

module OpenTelemetry
  module Instrumentation
    # google-cloud-firestore 向けの OpenTelemetry 計装。
    #
    # 利用者が直接触る公開APIは、このモジュールの with_attributes と、
    # SDK の c.use に渡す設定オプションだけに絞っている。
    module Firestore
      extend self

      CURRENT_ATTRIBUTES = Context.create_key('firestore-attributes')
      private_constant :CURRENT_ATTRIBUTES

      # 現在の（または渡された）コンテキストで有効な属性。with_attributes の外では空のHash。
      def attributes(context = nil)
        context ||= Context.current
        context.value(CURRENT_ATTRIBUTES) || {}
      end

      # 親コンテキストの属性に attributes をマージした、新しいコンテキストを返す。
      # 有効にするのは呼び出し側（Context.with_current や Context.attach）の仕事。
      # スレッドやジョブをまたいで属性を持ち運びたいときに使う。
      def context_with_attributes(attributes, parent_context: Context.current)
        parent_context.set_value(CURRENT_ATTRIBUTES, attributes(parent_context).merge(attributes))
      end

      # ブロック内で開始される Firestore のスパンすべてに、属性を足す。
      # 入れ子にすると外側の属性とマージされ、ブロックを抜けると元に戻る。
      # 利用者の属性は、自動で付く属性より優先される。
      #
      #   Firestore.with_attributes('app.tenant_id' => tenant.id) do
      #     db.doc("users/#{id}").get
      #   end
      #
      # attributes / context_with_attributes / with_attributes の3つ組は、
      # contrib の Redis、Helpers::Sql、Common::HTTP::ClientContext と同じ形にしてある。
      def with_attributes(attributes)
        Context.with_current(context_with_attributes(attributes)) do |context|
          yield attributes(context), context
        end
      end
    end
  end
end

require_relative 'firestore/version'
require_relative 'firestore/span_recorder'
require_relative 'firestore/patch'
require_relative 'firestore/instrumentation'
