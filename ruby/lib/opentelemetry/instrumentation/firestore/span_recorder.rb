# frozen_string_literal: true

module OpenTelemetry
  module Instrumentation
    module Firestore
      # Starts spans and applies common attributes, for both operation and RPC spans.
      module SpanRecorder
        extend self

        # Service#host is nil unless the user sets it; this is the endpoint the GAPIC client uses then.
        DEFAULT_HOST = 'firestore.googleapis.com:443'

        # The database semantic conventions don't list Firestore yet. This
        # follows the pattern of the values they do list for cloud databases
        # (gcp.spanner, aws.dynamodb, azure.cosmosdb).
        DB_SYSTEM_NAME = 'gcp.firestore'

        # Tracks the object_id of the innermost operation's receiver in Context so
        # a public method delegating to another public method on the same object
        # (Transaction#get calling Transaction#get_all) gets one span, not two,
        # without storing mutable state or retaining the receiver in Context.
        CURRENT_RECEIVER_ID = Context.create_key('firestore-operation-receiver')
        private_constant :CURRENT_RECEIVER_ID

        def operation(name, receiver:, target: receiver, path: false)
          return yield OpenTelemetry::Trace.current_span, false if current_receiver_id == receiver.object_id

          extra = { 'db.operation.name' => name }
          collection = collection_name(target)
          extra['db.collection.name'] = collection if collection
          if path && config[:record_document_paths]
            doc_path = document_path_of(target)
            extra['gcp.firestore.document_path'] = doc_path if doc_path
          end
          span_attributes = base_attributes(service_of(receiver), extra)
          with_span(name, attributes: span_attributes, kind: :internal) do |span|
            Context.with_value(CURRENT_RECEIVER_ID, receiver.object_id) { yield span, true }
          end
        end

        def without_current_operation(&)
          return yield if current_receiver_id.nil?

          Context.with_value(CURRENT_RECEIVER_ID, nil, &)
        end

        def rpc(name, service:, streaming:, &call)
          attributes = base_attributes(service, 'db.operation.name' => name)
          return with_span(name, attributes: attributes, kind: :client, &call) unless streaming

          # A streaming RPC's span lasts until the caller drains the stream or
          # stops iterating early. Each response is handed over in the caller's
          # context, so consumer code (and its errors) does not enter the RPC span.
          Enumerator.new do |yielder|
            caller_context = Context.current
            count = 0
            consumer_error = nil
            span = tracer.start_span(name, attributes: attributes, kind: :client)
            begin
              OpenTelemetry::Trace.with_span(span) do
                yield.each do |response|
                  count += 1
                  begin
                    Context.with_current(caller_context) { yielder.yield(response) }
                  rescue Exception => e # rubocop:disable Lint/RescueException -- re-raised; marks consumer errors
                    consumer_error = e
                    raise
                  end
                end
              end
            rescue Exception => e # rubocop:disable Lint/RescueException -- re-raised; matches Tracer#in_span
              record_error(span, e) unless e.equal?(consumer_error)
              raise
            ensure
              span.set_attribute('gcp.firestore.response_count', count) if span.recording?
              span.finish
            end
          end
        end

        private

        def current_receiver_id = Context.current.value(CURRENT_RECEIVER_ID)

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
          return DEFAULT_HOST unless host.is_a?(String) && !host.empty?

          cleaned = host.sub(%r{\A[a-zA-Z][a-zA-Z0-9+.-]*:///*}, '')
          cleaned = cleaned.split(%r{[/?#]}, 2).first
          return DEFAULT_HOST if cleaned.nil? || cleaned.empty?

          cleaned = cleaned.split('@', 2).last
          return DEFAULT_HOST if cleaned.nil? || cleaned.empty?

          if cleaned.start_with?('[')
            cleaned.match?(/\A\[[^\]]+\]:\d+\z/) ? cleaned : "#{cleaned}:443"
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
        def collection_name(subject, depth: 0)
          return nil if depth > 2

          case subject
          when ::Google::Cloud::Firestore::DocumentReference
            subject.document_path.split('/')[-2]
          when ::Google::Cloud::Firestore::Query
            subject.query&.from&.first&.collection_id # rubocop:disable Style/SafeNavigationChainLength -- each level is optional in the proto
          when ::Google::Cloud::Firestore::AggregateQuery
            query = subject.query if subject.respond_to?(:query)
            if query.is_a?(::Google::Cloud::Firestore::Query)
              collection_name(query, depth: depth + 1)
            else
              query&.from&.first&.collection_id # rubocop:disable Style/SafeNavigationChainLength -- v2.13 stores StructuredQuery directly
            end
          when String, Symbol
            parts = subject.to_s.split('/').reject(&:empty?)
            return nil if parts.empty?

            parts.size.even? ? parts[-2] : parts[-1]
          else
            collection_name(subject.ref, depth: depth + 1) if subject.respond_to?(:ref)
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

        def with_span(name, attributes:, kind:, &)
          span = tracer.start_span(name, attributes: attributes, kind: kind)
          OpenTelemetry::Trace.with_span(span, &)
        rescue Exception => e # rubocop:disable Lint/RescueException -- re-raised; matches Tracer#in_span
          record_error(span, e) if span
          raise
        ensure
          span&.finish
        end

        def record_error(span, error)
          span.record_exception(error)
          span.status = OpenTelemetry::Trace::Status.error("Unhandled exception of type: #{error.class}")
          span.set_attribute('error.type', error.class.name || error.class.to_s)
        end

        def tracer = Instrumentation.instance.tracer
        def config = Instrumentation.instance.config
      end
    end
  end
end
