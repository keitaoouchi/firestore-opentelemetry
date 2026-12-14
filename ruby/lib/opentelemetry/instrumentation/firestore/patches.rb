# frozen_string_literal: true

module OpenTelemetry
  module Instrumentation
    module Firestore
      # Everything this gem instruments, in one place: method names and the span names they produce.
      module Patches
        # Prepended to Google::Cloud::Firestore::DocumentReference.
        module DocumentReference
          extend Patch

          traces :get,    as: 'DocumentReference.Get',    path: true
          traces :create, as: 'DocumentReference.Create', path: true
          traces :set,    as: 'DocumentReference.Set',    path: true
          traces :update, as: 'DocumentReference.Update', path: true
          traces :delete, as: 'DocumentReference.Delete', path: true
          traces :cols, :collections, :list_collections, as: 'DocumentReference.ListCollections', path: true
        end

        # Prepended to Google::Cloud::Firestore::CollectionReference.
        module CollectionReference
          extend Patch

          traces :add,            as: 'CollectionReference.Add'
          traces :list_documents, as: 'CollectionReference.ListDocuments'
        end

        # Prepended to Google::Cloud::Firestore::Query, and so also to CollectionReference and CollectionGroup.
        module Query
          extend Patch

          traces :get, :run, as: 'Query.Get', lazy: true, counts: 'gcp.firestore.doc_count'
        end

        # Partitions are fetched eagerly, page by page, through PartitionQuery RPCs.
        module CollectionGroup
          extend Patch

          traces :partitions, as: 'PartitionQuery'
        end

        # Prepended to Google::Cloud::Firestore::AggregateQuery (count, sum, avg).
        module AggregateQuery
          extend Patch

          traces :get, as: 'AggregationQuery.Get', lazy: true
        end

        # Prepended to Google::Cloud::Firestore::Batch, the WriteBatch of other clients.
        module Batch
          extend Patch

          traces :commit, as: 'Batch.Commit'
        end

        # Prepended to Google::Cloud::Firestore::Client: the entry points of transactions.
        module Client
          extend Patch

          traces :transaction, :read_only_transaction, as: 'Transaction.Run'
        end

        # Prepended to Google::Cloud::Firestore::Transaction: reads and writes inside a transaction.
        module Transaction
          extend Patch

          # Transaction#get reads a document eagerly, but returns a lazy
          # Enumerator for a query, mirroring Query#get.
          document = lambda do |target = nil, *|
            case target
            when ::Google::Cloud::Firestore::DocumentReference then true
            when String, Symbol
              parts = target.to_s.split('/').reject(&:empty?)
              parts.size.even? && !parts.empty?
            else target.respond_to?(:ref) # DocumentSnapshot
            end
          end

          traces :get, :run,
                 as: ->(target = nil, *) { document.call(target) ? 'Transaction.Get.Document' : 'Transaction.Get.Query' },
                 lazy: ->(target = nil, *) { !document.call(target) },
                 counts: 'gcp.firestore.doc_count',
                 target: true,
                 path: ->(target = nil, *) { document.call(target) }
          traces :get_all, :get_docs, :get_documents, :find,
                 as: 'Transaction.Get.Documents', lazy: true, counts: 'gcp.firestore.doc_count'
          traces :get_aggregate, as: 'Transaction.Get.AggregationQuery', lazy: true, target: true
          traces :commit,        as: 'Transaction.Commit'
          traces :rollback,      as: 'Transaction.Rollback'
        end

        # Prepended to Google::Cloud::Firestore::Service, the layer that issues one gRPC call per method.
        module Service
          extend Patch

          rpc :get_documents,       as: 'BatchGetDocuments',   streaming: true
          rpc :run_query,           as: 'RunQuery',            streaming: true
          rpc :run_aggregate_query, as: 'RunAggregationQuery', streaming: true
          rpc :list_documents,      as: 'ListDocuments'
          rpc :list_collections,    as: 'ListCollectionIds'
          rpc :partition_query,     as: 'PartitionQuery'
          rpc :begin_transaction,   as: 'BeginTransaction'
          rpc :commit,              as: 'Commit'
          rpc :rollback,            as: 'Rollback'
          rpc :batch_write,         as: 'BatchWrite'
        end

        # Patches written with the Patch DSL, keyed by the class they are prepended to.
        DECLARATIVE = %i[DocumentReference CollectionReference Query CollectionGroup AggregateQuery Batch Client Transaction Service].freeze

        def self.apply
          firestore = ::Google::Cloud::Firestore
          DECLARATIVE.each do |name|
            firestore.const_get(name).prepend(const_get(name)) if firestore.const_defined?(name, false)
          end
        end
      end
    end
  end
end
