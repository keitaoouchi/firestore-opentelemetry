# frozen_string_literal: true

module OpenTelemetry
  module Instrumentation
    module Firestore
      # A small DSL for declaring which methods to wrap, and under which span name.
      #
      #   module Patches::Query
      #     extend Patch
      #     traces :get, :run, as: 'Query.Get', lazy: true, counts: 'gcp.firestore.doc_count'
      #   end
      #   ::Google::Cloud::Firestore::Query.prepend(Patches::Query)
      #
      # Each declaration defines a same-named method on the extending module.
      # Once that module is prepended, the wrapper runs first and calls `super`
      # to reach the original implementation.
      module Patch
        def traces(*method_names, as:, lazy: false, counts: nil, path: false, target: false)
          method_names.each do |method_name|
            traced_methods[method_name] = as
            define_traced_method(method_name, as, lazy: lazy, counts: counts, path: path, target: target)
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

        # Maps each declared method name to its span name.
        def traced_methods
          @traced_methods ||= {}
        end

        private

        def define_traced_method(method_name, span_name, lazy:, counts:, path:, target:)
          define_method(method_name) do |*args, **kwargs, &block|
            lazy_call = lazy && (lazy == true || lazy.call(*args))
            return super(*args, **kwargs, &block) if block.nil? && lazy_call

            name = span_name.is_a?(String) ? span_name : span_name.call(*args)
            subject = target && !args.empty? ? args.first : self
            record_path = path.respond_to?(:call) ? path.call(*args) : path

            SpanRecorder.operation(name, receiver: self, target: subject, path: record_path) do |span, owned|
              count = 0
              begin
                if block
                  super(*args, **kwargs) do |*yielded|
                    count += 1
                    SpanRecorder.without_current_operation { block.call(*yielded) }
                  end
                else
                  result = super(*args, **kwargs)
                  count = result.nil? ? 0 : 1
                  result
                end
              ensure
                span.set_attribute(counts, count) if counts && owned
              end
            end
          end
        end
      end
    end
  end
end
