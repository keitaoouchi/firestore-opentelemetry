# frozen_string_literal: true

module OpenTelemetry
  module Instrumentation
    module Firestore
      # スパンの開始・属性付け・例外記録を一手に引き受ける。
      #
      # Java / Node.js の公式実装は TraceUtil を Enabled / Disabled の2実装で切り替えるが、
      # Ruby では「install しなければ prepend されない」「Provider が無ければ OTel API が no-op」
      # の2つで無効化が表現できるので、切り替え用の抽象は置かない。
      module SpanRecorder
        extend self

        # Service#host は利用者が指定しないと nil になる。その場合に gapic クライアントが使う接続先。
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

          # ストリーミングRPCは、戻り値のストリームを読み切る（または途中で抜ける）までをスパンにする。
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
