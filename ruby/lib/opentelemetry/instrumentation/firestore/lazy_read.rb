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
      # 3. Registers finalizers on both the active driver and a stack-local
      #    sentinel inside drive so abandoned Fibers finish spans LIFO without
      #    retaining the Cursor through closure environments.
      module LazyRead
        ACTIVE_STATE = :otel_firestore_lazy_state
        BYPASS = :otel_firestore_lazy_bypass
        DOWNSTREAM_OP_ERROR = :otel_firestore_downstream_op_error
        DOWNSTREAM_RPC_ERROR = :otel_firestore_downstream_rpc_error
        private_constant :ACTIVE_STATE, :BYPASS, :DOWNSTREAM_OP_ERROR, :DOWNSTREAM_RPC_ERROR

        # Immutable operation metadata plus per-cursor handoff stack, kept separate
        # from Cursor so the Enumerator generator block never captures Cursor (self).
        Config = Struct.new(:raw_enum, :span_name, :receiver, :target, :counts, :path, :attributes, :handoff_stack) do
          def dup_for_copy
            self.class.new(raw_enum.dup, span_name, receiver, target, counts, path, attributes, [])
          end

          def push_handoff(context, driver)
            entry = { context: context, driver: driver }
            handoff_stack << entry
            entry
          end

          def pop_handoff(entry)
            handoff_stack.delete(entry)
          end

          def consume_handoff
            entry = handoff_stack.first
            handoff_stack.clear
            entry
          end
        end
        private_constant :Config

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
              should_push = root && !LazyRead.driver_active?(self)
              entry = should_push ? root.push_handoff(Context.current, self) : nil
              super()
            ensure
              root&.pop_handoff(entry) if entry
            end
          end

          def rewind
            LazyRead.finish_driver_state(self)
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
        # Firestore read. Keeps Cursor uncaptured by the generator Fiber so GC
        # collects Cursor directly on abandonment.
        class Cursor < ::Enumerator
          include DerivedHandoff

          attr_reader :config

          def initialize(raw_enum, span_name:, receiver:, target:, counts:, path:, attributes:)
            @config = Config.new(raw_enum, span_name, receiver, target, counts, path, attributes, [])
            @otel_firestore_root = self
            @otel_firestore_state_slot = nil
            super(&LazyRead.driver_proc(@config))
          end

          def initialize_copy(orig)
            super
            @config = orig.config.dup_for_copy
            @otel_firestore_root = self
            @otel_firestore_state_slot = nil
            ::Enumerator.instance_method(:initialize).bind_call(self, &LazyRead.driver_proc(@config))
          end

          def size = @config.raw_enum.size
          def push_handoff(context, driver) = @config.push_handoff(context, driver)
          def pop_handoff(entry) = @config.pop_handoff(entry)

          def rewind
            LazyRead.finish_driver_state(self)
            @config.raw_enum.rewind
            super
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

          def driver_proc(config)
            proc { |yielder| drive(config, yielder) }
          end

          def drive(config, yielder)
            state = State.new(counts_attr: config.counts)
            sentinel = Object.new
            ObjectSpace.define_finalizer(sentinel, finisher(state))
            caller_context, slot = adopt_handoff(config, state)

            with_active_state(state) do
              Context.with_current(caller_context) do
                SpanRecorder.operation(
                  config.span_name,
                  receiver: config.receiver,
                  target: config.target,
                  path: config.path,
                  attributes: config.attributes,
                  boundary: :operation
                ) do |span, owned|
                  if owned
                    state.operation_span = span
                    span.set_attribute(config.counts, 0) if config.counts
                  end
                  with_bypass(config.receiver) do
                    config.raw_enum.each do |*values|
                      state.record_yield!
                      yield_from_operation(caller_context) { yielder.yield(*values) }
                    end
                  end
                end
              end
            end
          ensure
            clear_downstream_errors
            slot[0] = nil if slot && slot[0].equal?(state)
            ObjectSpace.undefine_finalizer(sentinel) if sentinel
            state&.finish
          end

          def adopt_handoff(config, state)
            handoff = config.consume_handoff
            return [Context.current, nil] unless handoff

            [handoff[:context], attach_driver_state(handoff[:driver], state)]
          end

          def yield_from_operation(caller_context, &)
            Thread.current[DOWNSTREAM_OP_ERROR] = nil
            suspend_state { Context.with_current(caller_context, &) }
          rescue Exception => e # rubocop:disable Lint/RescueException -- marks consumer errors without altering propagation
            Thread.current[DOWNSTREAM_OP_ERROR] = e
            raise
          end

          def yield_from_rpc(caller_context, &)
            Thread.current[DOWNSTREAM_RPC_ERROR] = nil
            Context.with_current(caller_context, &)
          rescue Exception => e # rubocop:disable Lint/RescueException -- marks consumer errors without altering propagation
            Thread.current[DOWNSTREAM_RPC_ERROR] = e
            raise
          end

          def consume_downstream_error?(boundary, error)
            key = boundary == :operation ? DOWNSTREAM_OP_ERROR : DOWNSTREAM_RPC_ERROR
            return false unless Thread.current[key].equal?(error)

            Thread.current[key] = nil
            true
          end

          def clear_downstream_errors
            Thread.current[DOWNSTREAM_OP_ERROR] = nil
            Thread.current[DOWNSTREAM_RPC_ERROR] = nil
          end

          def driver_active?(driver)
            slot = driver.instance_variable_get(:@otel_firestore_state_slot)
            state = slot&.[](0)
            !state.nil? && !state.finished?
          end

          def attach_driver_state(driver, state)
            slot = driver.instance_variable_get(:@otel_firestore_state_slot)
            if slot.nil?
              slot = [state]
              driver.instance_variable_set(:@otel_firestore_state_slot, slot)
              ObjectSpace.define_finalizer(driver, slot_finisher(slot))
            else
              slot[0] = state
            end
            slot
          end

          def finish_driver_state(driver)
            slot = driver.instance_variable_get(:@otel_firestore_state_slot)
            return unless slot

            state = slot[0]
            slot[0] = nil
            state&.finish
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
            result.instance_variable_set(:@otel_firestore_state_slot, nil)
            result.extend(result.is_a?(::Enumerator::Lazy) ? LazyDerivedHandoff : DerivedHandoff)
          end

          # Defined as module singleton methods so finalizer closures capture
          # only the detached State or 1-element slot, never Cursor or Fiber.
          def finisher(state) = proc { state.finish }
          def slot_finisher(slot) = proc { slot[0]&.finish }
        end
      end
    end
  end
end
