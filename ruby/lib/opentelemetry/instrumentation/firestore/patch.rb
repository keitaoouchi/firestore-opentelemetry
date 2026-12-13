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
      #
      # - Aliases are listed explicitly. `alias` copies the method body at
      #   definition time, so wrapping only the original name leaves calls
      #   through the alias uninstrumented.
      # - `lazy: true` is for methods that return `enum_for(...)` when called
      #   without a block. Block-less calls pass straight through; the span
      #   starts only when the Enumerator is iterated and the method is
      #   re-invoked with a block. It may also be a Proc that receives the
      #   method's positional arguments, for methods that are lazy only for
      #   some arguments (Transaction#get is eager for a document, lazy for a query).
      # - `as:` is either a span name or a Proc that receives the positional
      #   arguments and returns one.
      # - `attributes:` are static attributes added to every span of the method.
      module Patch
        def traces(*method_names, as:, lazy: false, counts: nil, path: false, target: false, attributes: nil)
          method_names.each do |method_name|
            traced_methods[method_name] = as
            define_traced_method(method_name, as, lazy: lazy, counts: counts, path: path, target: target, attributes: attributes)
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

        def define_traced_method(method_name, span_name, lazy:, counts:, path:, target:, attributes:)
          define_method(method_name) do |*args, **kwargs, &block|
            lazy_call = lazy && (lazy == true || lazy.call(*args))
            return LazyRead.wrap(super(*args, **kwargs, &block), receiver: self) if block.nil? && lazy_call

            name = span_name.is_a?(String) ? span_name : span_name.call(*args)
            extra = attributes.respond_to?(:call) ? attributes.call(*args, **kwargs) : attributes
            subject = target && !args.empty? ? args.first : self
            record_path = path.respond_to?(:call) ? path.call(*args) : path

            if lazy_call && (root = LazyRead.consume_enumerating(self))
              return LazyRead.traverse(
                root,
                span_name: name,
                receiver: self,
                target: subject,
                counts: counts,
                path: record_path,
                attributes: extra
              ) do |state, caller_context|
                super(*args, **kwargs) do |*yielded|
                  state.record_yield!
                  LazyRead.yield_from_operation(caller_context) { block.call(*yielded) }
                end
              end
            end

            SpanRecorder.operation(name, receiver: self, target: subject, path: record_path, attributes: extra) do |span, owned|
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
