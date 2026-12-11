# frozen_string_literal: true

module OpenTelemetry
  module Instrumentation
    module Firestore
      # Everything this gem instruments, in one place: method names and the span names they produce.
      module Patches
        module DocumentReference
          extend Patch

          traces :get, as: 'DocumentReference.Get', path: true
          traces :set, as: 'DocumentReference.Set', path: true
        end

        module Query
          extend Patch

          traces :get, :run, as: 'Query.Get', lazy: true, counts: 'gcp.firestore.doc_count'
        end

        module Batch
          extend Patch

          traces :commit, as: 'Batch.Commit'
        end

        module Service
          extend Patch

          rpc :get_documents, as: 'BatchGetDocuments', streaming: true
          rpc :run_query,     as: 'RunQuery',          streaming: true
          rpc :commit,        as: 'Commit'
        end

        def self.apply
          constants.each do |name|
            ::Google::Cloud::Firestore.const_get(name).prepend(const_get(name))
          end
        end
      end
    end
  end
end
