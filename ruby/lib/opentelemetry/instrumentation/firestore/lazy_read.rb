# frozen_string_literal: true

module OpenTelemetry
  module Instrumentation
    module Firestore
      # Keeps the spans of a lazy read correct when it is read with
      # Enumerator#next rather than with a block.
      #
      # Enumerator#next runs the enumeration on a Fiber of its own, and the
      # OpenTelemetry context is Fiber-local. Without help, the operation span
      # would start with no parent, and if the caller stopped calling next, the
      # Fiber would stay suspended inside the spans and they would never end.
      #
      # So the Enumerator returned for a block-less call is extended with this
      # module. Each call of next (or peek) leaves the caller's context where
      # the Fiber can pick it up when it starts; the traced method, re-invoked
      # on that Fiber, adopts it. Spans started on the Fiber are tracked, and
      # finished when the read is abandoned: when the Enumerator is rewound or
      # garbage collected.
      module LazyRead
        PENDING = :otel_firestore_lazy_read_pending # thread-local: crosses into the new Fiber
        OPEN_SPANS = :otel_firestore_lazy_read_spans # fiber-local: the spans of this read
        private_constant :PENDING, :OPEN_SPANS

        class << self
          def wrap(enumerator)
            return enumerator unless enumerator.is_a?(::Enumerator)

            open_spans = []
            enumerator.instance_variable_set(:@otel_firestore_open_spans, open_spans)
            ObjectSpace.define_finalizer(enumerator, finisher(open_spans))
            enumerator.extend(self)
          end

          # Runs the block in the context of the caller of next, when called at
          # the start of a Fiber that next has just started.
          def adopt(&)
            pending = Thread.current.thread_variable_get(PENDING)
            return yield if pending.nil? || pending[:fiber].equal?(Fiber.current) || Thread.current[OPEN_SPANS]

            Thread.current.thread_variable_set(PENDING, nil)
            Thread.current[OPEN_SPANS] = pending[:open_spans]
            Context.with_current(pending[:context], &)
          end

          # Called by SpanRecorder for every span it starts.
          def track(span)
            open_spans = Thread.current[OPEN_SPANS]
            return yield if open_spans.nil?

            open_spans << span
            begin
              yield
            ensure
              open_spans.delete(span)
            end
          end

          # Innermost first, so that RPC spans end within their operation.
          def finish(open_spans)
            open_spans.reverse_each(&:finish)
            open_spans.clear
          end

          private

          # A finalizer must not refer to the object it finalizes.
          def finisher(open_spans) = proc { finish(open_spans) }
        end

        %i[next peek next_values peek_values].each do |method_name|
          define_method(method_name) do
            Thread.current.thread_variable_set(
              PENDING, { context: Context.current, fiber: Fiber.current, open_spans: @otel_firestore_open_spans }
            )
            super()
          ensure
            Thread.current.thread_variable_set(PENDING, nil)
          end
        end

        # Rewinding discards the Fiber of the read in progress.
        def rewind
          LazyRead.finish(@otel_firestore_open_spans)
          super
        end
      end
    end
  end
end
