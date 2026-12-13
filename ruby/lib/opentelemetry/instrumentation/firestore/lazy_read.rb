# frozen_string_literal: true

module OpenTelemetry
  module Instrumentation
    module Firestore
      # Keeps spans for lazy Enumerators accurate across both block-style
      # iteration and Enumerator#next / derived Enumerator pulls.
      #
      # Ruby runs Enumerator#next on an internal Fiber, and OpenTelemetry context
      # is Fiber-local. Returning a Cursor < ::Enumerator subclass:
      # 1. Propagates the pull-site Context into the traversal for direct pulls
      #    and derived Enumerator / Enumerable / Enumerator::Lazy chains.
      # 2. Restores the caller's Context and suspends producer span tracking
      #    whenever a value is yielded out, keeping user code out of operation
      #    and RPC spans (and isolating downstream consumer exceptions).
      # 3. Attaches a stack-local GC sentinel to each active traversal so spans
      #    close LIFO if an abandoned Fiber never unwinds.
      module LazyRead
        ACTIVE_STATE = :otel_firestore_lazy_state
        BYPASS = :otel_firestore_lazy_bypass
        private_constant :ACTIVE_STATE, :BYPASS

        # Detached per-traversal lifecycle state. Holds no reference back to the
        # Cursor, raw Enumerator, Fiber, or GC sentinel so finalized owners can
        # always be collected.
        class State
          attr_writer :operation_span

          def initialize(counts_attr:)
            @open_spans = []
            @counts_attr = counts_attr
            @count = 0
            @operation_span = nil
            @finished = false
          end

          def finished? = @finished
          def push_span(span) = (@open_spans << span)
          def claim_span?(span) = !@open_spans.delete(span).nil?

          def record_yield!
            @count += 1
            @operation_span&.set_attribute(@counts_attr, @count) if @counts_attr
          end

          def finish
            return if @finished

            @finished = true
            @operation_span&.set_attribute(@counts_attr, @count) if @counts_attr
            spans = @open_spans.reverse
            @open_spans.clear
            spans.each(&:finish)
          end
        end

        # Pull-site context handoff and downstream derived-enumerator propagation
        # shared by Cursor and any Enumerator derived from it.
        module DerivedHandoff
          ALWAYS_DERIVED = (%i[lazy chain chunk chunk_while slice_before slice_after slice_when] & ::Enumerator.instance_methods).freeze
          BLOCKLESS_OR_LAZY = (%i[
            with_index with_object each_with_index each_with_object each_entry each_slice each_cons
            reverse_each cycle map collect flat_map collect_concat select find_all filter
            filter_map reject grep grep_v zip take take_while drop drop_while uniq
            find detect find_index group_by partition sort_by max_by min_by minmax_by
            to_enum enum_for
          ] & ::Enumerator.instance_methods).freeze
          private_constant :ALWAYS_DERIVED, :BLOCKLESS_OR_LAZY

          %i[next peek next_values peek_values].each do |method_name|
            define_method(method_name) do
              root = @otel_firestore_root
              should_push = root && (@otel_firestore_driver_state.nil? || @otel_firestore_driver_state.finished?)
              entry = should_push ? root.push_handoff(Context.current, self) : nil
              super()
            ensure
              root&.pop_handoff(entry) if entry
            end
          end

          def rewind
            state = @otel_firestore_driver_state
            @otel_firestore_driver_state = nil
            state&.finish
            super
          end

          ALWAYS_DERIVED.each do |method_name|
            define_method(method_name) do |*args, **kwargs, &block|
              LazyRead.decorate_derived(super(*args, **kwargs, &block), @otel_firestore_root, self)
            end
          end

          BLOCKLESS_OR_LAZY.each do |method_name|
            define_method(method_name) do |*args, **kwargs, &block|
              result = super(*args, **kwargs, &block)
              return result if block && !is_a?(::Enumerator::Lazy)

              LazyRead.decorate_derived(result, @otel_firestore_root, self)
            end
          end
        end

        # Extra derived-enumerator methods that exist only on Enumerator::Lazy
        # on supported Ruby versions, keeping plain Enumerator#respond_to? clean.
        module LazyDerivedHandoff
          include DerivedHandoff

          LAZY_ONLY = (%i[compact eager] & ::Enumerator::Lazy.instance_methods(false)).freeze
          private_constant :LAZY_ONLY

          LAZY_ONLY.each do |method_name|
            define_method(method_name) do |*args, **kwargs, &block|
              LazyRead.decorate_derived(super(*args, **kwargs, &block), @otel_firestore_root, self)
            end
          end
        end

        # An Enumerator subclass owning the operation span lifecycle for a lazy
        # Firestore read. Supports dup/clone without mutating upstream sources.
        class Cursor < ::Enumerator
          include DerivedHandoff

          attr_reader :raw_enum

          def initialize(raw_enum, span_name:, receiver:, target:, counts:, path:, attributes:)
            @raw_enum = raw_enum
            @span_name = span_name
            @receiver = receiver
            @target = target
            @counts = counts
            @path = path
            @attributes = attributes
            @handoff_stack = []
            @otel_firestore_root = self
            @otel_firestore_driver_state = nil
            super(-> { @raw_enum.size }) { |yielder| drive(yielder) }
          end

          def initialize_copy(orig)
            super
            @raw_enum = orig.raw_enum.dup
            @handoff_stack = []
            @otel_firestore_root = self
            @otel_firestore_driver_state = nil
            ::Enumerator.instance_method(:initialize).bind_call(self, -> { @raw_enum.size }) { |yielder| drive(yielder) }
          end

          def rewind
            state = @otel_firestore_driver_state
            @otel_firestore_driver_state = nil
            state&.finish
            @raw_enum.rewind
            super
          end

          def push_handoff(context, driver)
            entry = { context: context, driver: driver }
            @handoff_stack << entry
            entry
          end

          def pop_handoff(entry)
            @handoff_stack.delete(entry)
          end

          private

          def consume_handoff
            entry = @handoff_stack.first
            @handoff_stack.clear
            entry
          end

          def drive(yielder)
            state = State.new(counts_attr: @counts)
            sentinel = Object.new
            ObjectSpace.define_finalizer(sentinel, LazyRead.finisher(state))

            handoff = consume_handoff
            if handoff
              handoff[:driver].instance_variable_set(:@otel_firestore_driver_state, state)
              caller_context = handoff[:context]
            else
              caller_context = Context.current
            end

            downstream = nil
            LazyRead.with_active_state(state) do
              Context.with_current(caller_context) do
                SpanRecorder.operation(
                  @span_name,
                  receiver: @receiver,
                  target: @target,
                  path: @path,
                  attributes: @attributes,
                  exclude_error: ->(e) { downstream.equal?(e) }
                ) do |span, owned|
                  if owned
                    state.operation_span = span
                    span.set_attribute(@counts, 0) if @counts
                  end
                  LazyRead.with_bypass(@receiver) do
                    @raw_enum.each do |*values|
                      state.record_yield!
                      LazyRead.suspend_state do
                        Context.with_current(caller_context) do
                          downstream = nil
                          yielder.yield(*values)
                        rescue Exception => e # rubocop:disable Lint/RescueException -- identifies consumer errors without altering propagation
                          downstream = e
                          raise
                        end
                      end
                    end
                  end
                end
              end
            end
          ensure
            ObjectSpace.undefine_finalizer(sentinel) if sentinel
            state&.finish
          end
        end

        class << self
          def wrap(enumerator, span_name:, receiver:, target:, counts:, path:, attributes:)
            return enumerator unless enumerator.is_a?(::Enumerator)
            return enumerator if enumerator.is_a?(Cursor)

            Cursor.new(
              enumerator,
              span_name: span_name,
              receiver: receiver,
              target: target,
              counts: counts,
              path: path,
              attributes: attributes
            )
          end

          def active_state = Thread.current[ACTIVE_STATE]

          def with_active_state(state)
            previous = Thread.current[ACTIVE_STATE]
            Thread.current[ACTIVE_STATE] = state
            yield
          ensure
            Thread.current[ACTIVE_STATE] = previous
          end

          def suspend_state(&) = with_active_state(nil, &)

          def with_bypass(receiver)
            previous = Thread.current[BYPASS]
            Thread.current[BYPASS] = receiver
            yield
          ensure
            Thread.current[BYPASS] = previous
          end

          def consume_bypass?(receiver)
            return false unless Thread.current[BYPASS].equal?(receiver)

            Thread.current[BYPASS] = nil
            true
          end

          def decorate_derived(result, root, source)
            return result unless result.is_a?(::Enumerator) && !result.equal?(source) && !result.frozen?
            return result if result.is_a?(Cursor) || result.singleton_class.include?(DerivedHandoff)

            result.instance_variable_set(:@otel_firestore_root, root)
            result.instance_variable_set(:@otel_firestore_driver_state, nil)
            result.extend(result.is_a?(::Enumerator::Lazy) ? LazyDerivedHandoff : DerivedHandoff)
          end

          # Defined as a module singleton method so the finalizer closure
          # captures only the detached State, never sentinel, Cursor, or Fiber.
          def finisher(state) = proc { state.finish }
        end
      end
    end
  end
end
