# frozen_string_literal: true

module OpenTelemetry
  module Instrumentation
    module Firestore
      # パッチモジュールを宣言的に書くためのDSL。
      #
      #   module Patches::Query
      #     extend Patch
      #     traces :get, :run, as: 'Query.Get', lazy: true, counts: 'gcp.firestore.doc_count'
      #   end
      #   ::Google::Cloud::Firestore::Query.prepend(Patches::Query)
      #
      # extend したモジュールに、指定したメソッドと同名のメソッドを define_method で生やす。
      # prepend されると元のメソッドより先に呼ばれ、super で元の実装に委譲する。
      #
      # - 複数のメソッド名を並べるのは alias 対策。alias は定義時点の本体の複製なので、
      #   元の名前だけを上書きしても別名側は計装を通らない。
      # - lazy: true は「ブロックが無ければ enum_for で自分を返す」メソッド用。
      #   ブロック無しの呼び出しは素通しし、Enumerator が回されて
      #   ブロック付きで呼び直されたときだけスパンを開始する。
      module Patch
        def traces(*method_names, as:, lazy: false, counts: nil, path: false)
          method_names.each do |method_name|
            traced_methods[method_name] = as
            define_traced_method(method_name, as, lazy: lazy, counts: counts, path: path)
          end
        end

        def rpc(*method_names, as:, streaming: false)
          method_names.each do |method_name|
            traced_methods[method_name] = as
            define_method(method_name) do |*args, **kwargs, &block|
              SpanRecorder.rpc(as, service: self, streaming: streaming) { super(*args, **kwargs, &block) }
            end
          end
        end

        # 宣言されたメソッド名とスパン名の対応表。
        def traced_methods
          @traced_methods ||= {}
        end

        private

        def define_traced_method(method_name, span_name, lazy:, counts:, path:)
          define_method(method_name) do |*args, **kwargs, &block|
            return super(*args, **kwargs, &block) if lazy && block.nil?

            SpanRecorder.operation(span_name, receiver: self, path: path) do |span|
              next super(*args, **kwargs, &block) unless counts && block

              count = 0
              super(*args, **kwargs) do |*yielded|
                count += 1
                block.call(*yielded)
              end
            ensure
              span.set_attribute(counts, count) if counts && block
            end
          end
        end
      end
    end
  end
end
