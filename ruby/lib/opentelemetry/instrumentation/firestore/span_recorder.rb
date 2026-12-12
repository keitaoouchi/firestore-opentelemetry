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

        def operation(name, receiver:, path: false, attributes: nil)
          return yield OpenTelemetry::Trace.current_span if current_operation&.receiver.equal?(receiver)

          extra = attributes
          extra = (extra || {}).merge('gcp.firestore.document_path' => receiver.path) if path && config[:record_document_paths]
          span_attributes = base_attributes(service_of(receiver), extra)
          span_attributes['db.operation.name'] = name
          collection = collection_name(receiver)
          span_attributes['db.collection.name'] = collection if collection
          in_span(name, attributes: span_attributes, kind: :internal) do |span|
            Context.with_value(CURRENT_OPERATION, Operation.new(receiver, {})) { yield span }
          end
        end

        def current_operation = Context.current.value(CURRENT_OPERATION)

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
            in_span(name, attributes: attributes, links: links, kind: :internal, &block)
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
          attributes = base_attributes(service)
          attributes['db.operation.name'] = name
          return in_span(name, attributes: attributes, kind: :client, &call) unless streaming

          # A streaming RPC's span lasts until the caller drains the stream or
          # stops iterating early. Each response is handed over in the caller's
          # context, so the code that consumes it (a block given to Query#get,
          # say) does not run inside the RPC span.
          Enumerator.new do |yielder|
            caller_context = Context.current
            in_span(name, attributes: attributes, kind: :client) do
              yield.each { |response| Context.with_current(caller_context) { yielder << response } }
            end
          end
        end

        def rpc_as_events(name, streaming:, &call)
          span = OpenTelemetry::Trace.current_span
          span.add_event("Firestore.#{name}: Start")
          return yield.tap { span.add_event("Firestore.#{name}: Completed") } unless streaming

          Enumerator.new do |yielder|
            count = 0
            yield.each do |response|
              count += 1
              yielder << response
            end
            span.add_event("Firestore.#{name}: Completed", attributes: { 'gcp.firestore.response_count' => count })
          end
        end

        # User attributes from with_attributes are merged last so they win.
        def base_attributes(service, extra = nil)
          attributes = {
            'db.system.name' => DB_SYSTEM_NAME,
            'gcp.resource.name' => "//firestore.googleapis.com/projects/#{service.project}/databases/#{service.database}",
            'gcp.firestore.settings.project_id' => service.project,
            'gcp.firestore.settings.database_id' => service.database,
            'gcp.firestore.settings.host' => service.host || DEFAULT_HOST
          }
          attributes['peer.service'] = config[:peer_service] if config[:peer_service]
          attributes.merge!(extra) if extra
          attributes.merge(Firestore.attributes)
        end

        # The collection ID, not its path: paths contain document IDs, which
        # are high-cardinality and may be personal data.
        def collection_name(receiver)
          case receiver
          when ::Google::Cloud::Firestore::DocumentReference
            receiver.document_path.split('/')[-2]
          when ::Google::Cloud::Firestore::Query
            receiver.query&.from&.first&.collection_id # rubocop:disable Style/SafeNavigationChainLength -- each level is optional in the proto
          end
        end

        def service_of(receiver)
          return receiver if receiver.is_a?(::Google::Cloud::Firestore::Service)
          return receiver.service if receiver.respond_to?(:service)

          receiver.client.service
        end

        # Tracer#in_span records the exception and sets the status; error.type
        # is added here, with the full class name as in exception.type.
        def in_span(name, **options)
          tracer.in_span(name, **options) do |span, context|
            LazyRead.track(span) { yield span, context }
          rescue Exception => e # rubocop:disable Lint/RescueException -- re-raised; in_span itself rescues Exception
            span.set_attribute('error.type', e.class.name)
            raise
          end
        end

        def tracer = Instrumentation.instance.tracer
        def config = Instrumentation.instance.config
      end
    end
  end
end
