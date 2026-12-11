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

        def operation(name, receiver:, path: false, &block)
          attributes = base_attributes(service_of(receiver))
          attributes['gcp.firestore.document_path'] = receiver.path if path && config[:record_document_paths]
          tracer.in_span(name, attributes: attributes, kind: :internal, &block)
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
          return tracer.in_span(name, attributes: attributes, kind: :client, &call) unless streaming

          # A streaming RPC's span lasts until the caller drains the stream or stops iterating early.
          Enumerator.new do |yielder|
            tracer.in_span(name, attributes: attributes, kind: :client) do
              call.call.each { |response| yielder << response }
            end
          end
        end

        def rpc_as_events(name, streaming:, &call)
          span = OpenTelemetry::Trace.current_span
          span.add_event("Firestore.#{name}: Start")
          return call.call.tap { span.add_event("Firestore.#{name}: Completed") } unless streaming

          Enumerator.new do |yielder|
            count = 0
            call.call.each do |response|
              count += 1
              yielder << response
            end
            span.add_event("Firestore.#{name}: Completed", attributes: { 'gcp.firestore.response_count' => count })
          end
        end

        def base_attributes(service)
          attributes = {
            'gcp.resource.name' => "//firestore.googleapis.com/projects/#{service.project}/databases/#{service.database}",
            'gcp.firestore.settings.project_id' => service.project,
            'gcp.firestore.settings.database_id' => service.database,
            'gcp.firestore.settings.host' => service.host || DEFAULT_HOST
          }
          attributes['peer.service'] = config[:peer_service] if config[:peer_service]
          attributes.merge(Firestore.attributes)
        end

        def service_of(receiver)
          return receiver if receiver.is_a?(::Google::Cloud::Firestore::Service)
          return receiver.service if receiver.respond_to?(:service)

          receiver.client.service
        end

        def tracer = Instrumentation.instance.tracer
        def config = Instrumentation.instance.config
      end
    end
  end
end
