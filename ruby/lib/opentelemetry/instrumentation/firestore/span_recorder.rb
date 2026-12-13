# frozen_string_literal: true

module OpenTelemetry
  module Instrumentation
    module Firestore
      # Starts spans and applies common attributes, for both operation and RPC spans.
      #
      # The official Java and Node.js clients switch between an enabled and a
      # disabled TraceUtil. Ruby does not need that indirection: if the
      # instrumentation is not installed nothing is prepended, and without a
      # TracerProvider the OpenTelemetry API is already a no-op.
      module SpanRecorder
        extend self

        # Service#host is nil unless the user sets it; this is the endpoint the GAPIC client uses then.
        DEFAULT_HOST = 'firestore.googleapis.com:443'

        # The database semantic conventions don't list Firestore yet. This
        # follows the pattern of the values they do list for cloud databases
        # (gcp.spanner, aws.dynamodb, azure.cosmosdb).
        DB_SYSTEM_NAME = 'gcp.firestore'

        # The innermost operation in progress: its receiver, plus a mutable Hash
        # that patches can use to keep per-operation state. An operation that
        # delegates to another public method on the same object (Transaction#get
        # calling Transaction#get_all, for example) gets one span, not two.
        Operation = Struct.new(:receiver, :state)
        CURRENT_OPERATION = Context.create_key('firestore-operation')
        private_constant :CURRENT_OPERATION

        def operation(name, receiver:, target: receiver, path: false, attributes: nil, exclude_error: nil)
          return yield OpenTelemetry::Trace.current_span, false if current_operation&.receiver.equal?(receiver)

          extra = { 'db.operation.name' => name }
          collection = collection_name(target)
          extra['db.collection.name'] = collection if collection
          extra.merge!(attributes) if attributes
          if path && config[:record_document_paths]
            doc_path = document_path_of(target)
            extra['gcp.firestore.document_path'] = doc_path if doc_path
          end
          span_attributes = base_attributes(service_of(receiver), extra)
          with_managed_span(name, attributes: span_attributes, kind: :internal, exclude_error: exclude_error) do |span|
            Context.with_value(CURRENT_OPERATION, Operation.new(receiver, {})) { yield span, true }
          end
        end

        def current_operation = Context.current.value(CURRENT_OPERATION)

        def without_current_operation(&)
          return yield if current_operation.nil?

          Context.with_value(CURRENT_OPERATION, nil, &)
        end

        # A span for work that runs on a background thread on behalf of writes
        # enqueued from several contexts (BulkWriter batches). The first context
        # becomes the parent, so with_attributes and the trace carry over; the
        # spans of the other contexts are attached as links.
        def batch(name, service:, contexts:, &block)
          Context.with_current(contexts.first) do
            parent_id = OpenTelemetry::Trace.current_span.context.span_id
            links = contexts.drop(1)
                            .map { |c| OpenTelemetry::Trace.current_span(c).context }
                            .select { |sc| sc.valid? && sc.span_id != parent_id }
                            .uniq(&:span_id)
                            .map { |sc| OpenTelemetry::Trace::Link.new(sc) }
            attributes = base_attributes(service, 'db.operation.name' => name)
            with_managed_span(name, attributes: attributes, links: links, kind: :internal, &block)
          end
        end

        def rpc(name, service:, streaming:, &call)
          case config[:rpc_spans]
          when :event then rpc_as_events(name, streaming: streaming, &call)
          else rpc_as_span(name, service: service, streaming: streaming, &call)
          end
        end

        private

        def rpc_as_span(name, service:, streaming:, &call)
          attributes = base_attributes(service, 'db.operation.name' => name)
          return with_managed_span(name, attributes: attributes, kind: :client, &call) unless streaming

          # A streaming RPC's span lasts until the caller drains the stream or
          # stops iterating early. Each response is handed over in the caller's
          # context, so consumer code (and its errors) does not enter the RPC span.
          Enumerator.new do |yielder|
            caller_context = Context.current
            count = 0
            downstream = nil
            with_managed_span(
              name,
              attributes: attributes,
              kind: :client,
              exclude_error: ->(e) { downstream.equal?(e) }
            ) do |span|
              yield.each do |response|
                count += 1
                span.set_attribute('gcp.firestore.response_count', count)
                begin
                  Context.with_current(caller_context) do
                    downstream = nil
                    yielder.yield(response)
                  end
                rescue Exception => e # rubocop:disable Lint/RescueException -- marks consumer errors without altering propagation
                  downstream = e
                  raise
                end
              end
            ensure
              span&.set_attribute('gcp.firestore.response_count', count)
            end
          end
        end

        def rpc_as_events(name, streaming:, &call)
          span = OpenTelemetry::Trace.current_span
          span.add_event("Firestore.#{name}: Start")
          return yield.tap { span.add_event("Firestore.#{name}: Completed") } unless streaming

          Enumerator.new do |yielder|
            caller_context = Context.current
            count = 0
            rpc_failed = false
            downstream = nil
            begin
              yield.each do |response|
                count += 1
                begin
                  Context.with_current(caller_context) do
                    downstream = nil
                    yielder.yield(response)
                  end
                rescue Exception => e # rubocop:disable Lint/RescueException -- distinguishes consumer errors from RPC errors
                  downstream = e
                  raise
                end
              end
            rescue Exception => e # rubocop:disable Lint/RescueException
              rpc_failed = true unless downstream.equal?(e)
              raise
            ensure
              span.add_event("Firestore.#{name}: Completed", attributes: { 'gcp.firestore.response_count' => count }) unless rpc_failed
            end
          end
        end

        # User attributes from with_attributes are merged last so they win.
        def base_attributes(service, extra = nil)
          attributes = {
            'db.system.name' => DB_SYSTEM_NAME,
            'gcp.resource.name' => "//firestore.googleapis.com/projects/#{service.project}/databases/#{service.database}",
            'gcp.firestore.settings.project_id' => service.project,
            'gcp.firestore.settings.database_id' => service.database,
            'gcp.firestore.settings.host' => normalize_host(service.host)
          }
          attributes['peer.service'] = config[:peer_service] if config[:peer_service]
          attributes.merge!(extra) if extra
          attributes.merge(Firestore.attributes)
        end

        def normalize_host(host)
          return DEFAULT_HOST if host.nil? || host.empty?

          cleaned = host.sub(%r{\Ahttps?://}i, '').split('/', 2).first
          return DEFAULT_HOST if cleaned.nil? || cleaned.empty?

          if cleaned.start_with?('[')
            cleaned.match?(/\]:\d+\z/) ? cleaned : "#{cleaned}:443"
          elsif cleaned.count(':') > 1
            "[#{cleaned}]:443"
          elsif cleaned.include?(':')
            cleaned
          else
            "#{cleaned}:443"
          end
        end

        # The collection ID, not its path: paths contain document IDs, which
        # are high-cardinality and may be personal data.
        def collection_name(subject)
          case subject
          when ::Google::Cloud::Firestore::DocumentReference
            subject.document_path.split('/')[-2]
          when ::Google::Cloud::Firestore::Query
            subject.query&.from&.first&.collection_id # rubocop:disable Style/SafeNavigationChainLength -- each level is optional in the proto
          when ::Google::Cloud::Firestore::AggregateQuery
            collection_name(subject.query) if subject.respond_to?(:query)
          when String, Symbol
            parts = subject.to_s.split('/').reject(&:empty?)
            return nil if parts.empty?

            parts.size.even? ? parts[-2] : parts[-1]
          else
            collection_name(subject.ref) if subject.respond_to?(:ref)
          end
        end

        def document_path_of(subject)
          case subject
          when ::Google::Cloud::Firestore::DocumentReference
            subject.document_path
          when String, Symbol
            parts = subject.to_s.split('/').reject(&:empty?)
            parts.join('/') if parts.size.even? && !parts.empty?
          else
            if subject.respond_to?(:document_path)
              subject.document_path
            elsif subject.respond_to?(:ref) && subject.ref.respond_to?(:document_path)
              subject.ref.document_path
            end
          end
        end

        def service_of(receiver)
          return receiver if receiver.is_a?(::Google::Cloud::Firestore::Service)
          return receiver.service if receiver.respond_to?(:service)

          receiver.client.service
        end

        # Starts and manages a span without Tracer#in_span's unconditional error
        # recording, so downstream consumer errors can be excluded explicitly and
        # abandoned lazy reads finish through LazyRead::State without double-ending.
        def with_managed_span(name, attributes:, kind:, links: nil, exclude_error: nil, &)
          span = tracer.start_span(name, attributes: attributes, links: links, kind: kind)
          state = LazyRead.active_state
          state&.push_span(span)
          OpenTelemetry::Trace.with_span(span, &)
        rescue Exception => e # rubocop:disable Lint/RescueException -- re-raised; matches Tracer#in_span
          record_error(span, e) if span && !exclude_error&.call(e)
          raise
        ensure
          span.finish if span && (state.nil? || state.claim_span?(span))
        end

        def record_error(span, error)
          span.record_exception(error)
          span.status = OpenTelemetry::Trace::Status.error("Unhandled exception of type: #{error.class}")
          span.set_attribute('error.type', error.class.name)
        end

        def tracer = Instrumentation.instance.tracer
        def config = Instrumentation.instance.config
      end
    end
  end
end
