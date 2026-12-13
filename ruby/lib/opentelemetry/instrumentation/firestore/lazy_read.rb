# frozen_string_literal: true

module OpenTelemetry
  module Instrumentation
    module Firestore
      # Keeps spans for lazy Enumerators accurate across both block-style
      # iteration and Enumerator#next / derived Enumerator pulls.
      #
      # Extending the single Enumerator returned by an upstream lazy method avoids
      # wrapping it in a second Enumerator::Generator Fiber while ensuring:
      # 1. Pull-site Context is handed off into the traversal for direct pulls
      #    and derived Enumerator / Enumerable / Enumerator::Lazy chains.
      # 2. Caller Context is restored and producer span tracking is suspended
      #    around each yielded item, keeping user code (and its errors) out of
      #    operation and RPC spans.
      # 3. Both the pull driver and a stack-local sentinel register finalizers so
      #    abandoned Enumerators finish spans LIFO without retaining closures.
      module LazyRead
        ACTIVE_STATE = :otel_firestore_lazy_state
        ENUMERATING = :otel_firestore_enumerating
        DOWNSTREAM_OP_ERROR = :otel_firestore_downstream_op_error
        DOWNSTREAM_RPC_ERROR = :otel_firestore_downstream_rpc_error
        private_constant :ACTIVE_STATE, :ENUMERATING, :DOWNSTREAM_OP_ERROR, :DOWNSTREAM_RPC_ERROR

        # Detached per-traversal lifecycle state. Holds no reference back to the
        # Enumerator, Fiber, or GC sentinel so abandoned owners can always be collected.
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
            @operation_span.set_attribute(@counts_attr, @count) if @counts_attr && @operation_span&.recording?
          end

          def finish
            return if @finished

            @finished = true
            return if @open_spans.empty?

            @operation_span.set_attribute(@counts_attr, @count) if @counts_attr && @operation_span&.recording?
            spans = @open_spans.reverse
            @open_spans.clear
            spans.each(&:finish)
          end
        end

        # Pull-site context handoff, traversal tagging, and derived-enumerator
        # propagation shared by Root and any Enumerator derived from it.
        module DerivedHandoff
          ALWAYS_DERIVED = (%i[lazy chain chunk chunk_while slice_before slice_after slice_when] & ::Enumerator.instance_methods).freeze
          DIRECT_BLOCK_ENUMERATORS = (%i[each_with_index with_index each_with_object with_object] & ::Enumerator.instance_methods).freeze
          BLOCKLESS_OR_LAZY = (%i[
            each_entry each_slice each_cons
            reverse_each cycle map collect flat_map collect_concat select find_all filter
            filter_map reject grep grep_v zip take take_while drop drop_while uniq
            find detect find_index group_by partition sort_by max_by min_by minmax_by
            to_enum enum_for
          ] & ::Enumerator.instance_methods).freeze
          private_constant :ALWAYS_DERIVED, :DIRECT_BLOCK_ENUMERATORS, :BLOCKLESS_OR_LAZY

          def each(...)
            return LazyRead.decorate_derived(super, @otel_firestore_root, self) unless block_given?

            LazyRead.with_enumerating(@otel_firestore_root) { super }
          end

          DIRECT_BLOCK_ENUMERATORS.each do |method_name|
            define_method(method_name) do |*args, **kwargs, &block|
              return LazyRead.with_enumerating(@otel_firestore_root) { super(*args, **kwargs, &block) } if block && !is_a?(::Enumerator::Lazy)

              LazyRead.decorate_derived(super(*args, **kwargs, &block), @otel_firestore_root, self)
            end
          end

          %i[next peek next_values peek_values].each do |method_name|
            define_method(method_name) do
              root = @otel_firestore_root
              should_push = root && !LazyRead.driver_active?(self)
              entry = should_push ? root.otel_firestore_push_handoff(Context.current, self) : nil
              super()
            ensure
              root&.otel_firestore_pop_handoff(entry) if entry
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

        # Extended directly onto the root Enumerator returned by an upstream lazy
        # method, preserving dup/clone without a secondary Enumerator wrapper.
        module Root
          include DerivedHandoff

          def dup
            LazyRead.wrap(super, receiver: @otel_firestore_receiver)
          end

          def initialize_clone(orig, **)
            super
            @otel_firestore_root = self
            @otel_firestore_handoff_stack = []
            @otel_firestore_state_slot = nil
          end

          def otel_firestore_push_handoff(context, driver)
            entry = { context: context, driver: driver }
            @otel_firestore_handoff_stack << entry
            entry
          end

          def otel_firestore_pop_handoff(entry)
            @otel_firestore_handoff_stack.delete(entry)
          end

          def otel_firestore_consume_handoff
            entry = @otel_firestore_handoff_stack.first
            @otel_firestore_handoff_stack.clear
            entry
          end
        end

        class << self
          def wrap(enumerator, receiver:)
            return enumerator unless enumerator.is_a?(::Enumerator) && !enumerator.frozen?
            return enumerator if enumerator.singleton_class.include?(Root)

            enumerator.instance_variable_set(:@otel_firestore_receiver, receiver)
            enumerator.instance_variable_set(:@otel_firestore_root, enumerator)
            enumerator.instance_variable_set(:@otel_firestore_handoff_stack, [])
            enumerator.instance_variable_set(:@otel_firestore_state_slot, nil)
            enumerator.extend(Root)
          end

          def with_enumerating(root)
            previous = Thread.current[ENUMERATING]
            return yield if previous.equal?(root)

            Thread.current[ENUMERATING] = root
            yield
          ensure
            Thread.current[ENUMERATING] = previous unless previous.equal?(root)
          end

          def consume_enumerating(receiver)
            root = Thread.current[ENUMERATING]
            return nil unless root && root.instance_variable_get(:@otel_firestore_receiver).equal?(receiver)

            Thread.current[ENUMERATING] = nil
            root
          end

          def traverse(root, span_name:, receiver:, target:, counts:, path:, attributes:)
            state = State.new(counts_attr: counts)
            sentinel = Object.new
            ObjectSpace.define_finalizer(sentinel, finisher(state))
            caller_context, slot = adopt_handoff(root, state)

            with_active_state(state) do
              Context.with_current(caller_context) do
                SpanRecorder.operation(
                  span_name,
                  receiver: receiver,
                  target: target,
                  path: path,
                  attributes: attributes,
                  boundary: :operation
                ) do |span, owned|
                  if owned
                    state.operation_span = span
                    span.set_attribute(counts, 0) if counts
                  end
                  yield(state, caller_context)
                end
              end
            end
          ensure
            clear_downstream_errors
            slot[0] = nil if slot && slot[0].equal?(state)
            ObjectSpace.undefine_finalizer(sentinel) if sentinel
            state&.finish
          end

          def adopt_handoff(root, state)
            handoff = root.otel_firestore_consume_handoff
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

          def decorate_derived(result, root, source)
            return result unless result.is_a?(::Enumerator) && !result.equal?(source) && !result.frozen?
            return result if result.singleton_class.include?(DerivedHandoff)

            result.instance_variable_set(:@otel_firestore_root, root)
            result.instance_variable_set(:@otel_firestore_state_slot, nil)
            result.extend(result.is_a?(::Enumerator::Lazy) ? LazyDerivedHandoff : DerivedHandoff)
          end

          # Defined as module singleton methods so finalizer closures capture
          # only the detached State or 1-element slot, never the Enumerator or Fiber.
          def finisher(state) = proc { state.finish }
          def slot_finisher(slot) = proc { slot[0]&.finish }
        end
      end
    end
  end
end
