# frozen_string_literal: true

# A stand-in for google-cloud-firestore that reproduces only its call structure.
# It keeps the parts that instrumentation tends to get wrong identical to the real
# gem: the call nesting (DocumentReference#get -> Client#get_all ->
# Service#get_documents, etc.), aliases, lazily returned Enumerators, the
# transaction retry loop and BulkWriter's background threads.
module Google
  module Cloud
    class Error < StandardError; end
    class AbortedError < Error; end

    module Firestore
      VERSION = '3.3.0'

      class BulkWriterError < Google::Cloud::Error; end

      class Service
        attr_reader :project, :database, :host

        def initialize(project: 'demo-project', database: '(default)', host: 'firestore.googleapis.com:443')
          @project = project
          @database = database
          @host = host
          @failures = []
        end

        # Makes the next `count` RPCs raise `error`.
        def fail_next(error = StandardError.new('UNAVAILABLE'), count: 1)
          @failures.concat([error] * count)
        end

        def get_documents(paths, mask: nil, transaction: nil, read_time: nil)
          raise_if_requested
          paths.map { |path| { path: path } }.each
        end

        def run_query(parent, _query, transaction: nil, read_time: nil, explain_options: nil)
          raise_if_requested
          Array.new(3) { |i| { path: "#{parent}/doc#{i}" } }.each
        end

        def run_aggregate_query(_parent, _aggregation, transaction: nil, explain_options: nil)
          raise_if_requested
          [{ count: 3 }].each
        end

        def list_documents(parent, collection_id, token: nil, max: nil, read_time: nil)
          raise_if_requested
          ["#{parent}/#{collection_id}/a", "#{parent}/#{collection_id}/b"]
        end

        def list_collections(parent, token: nil, max: nil, read_time: nil)
          raise_if_requested
          ["#{parent}/sub"]
        end

        # Two pages of one cursor each, like the real paged response.
        def partition_query(parent, _query, _partition_count, token: nil, max: nil, read_time: nil)
          raise_if_requested
          Struct.new(:partitions, :next_page_token).new(["#{parent}/cursor-#{token || 0}"], token ? '' : '1')
        end

        def begin_transaction(_options)
          raise_if_requested
          'tx-1'
        end

        def commit(writes, transaction: nil)
          raise_if_requested
          { write_count: writes.size }
        end

        def rollback(_transaction)
          raise_if_requested
          nil
        end

        def batch_write(writes)
          raise_if_requested
          writes.map { :ok }
        end

        private

        def raise_if_requested
          error = @failures.shift
          raise error if error
        end
      end

      class Client
        attr_reader :service

        def initialize(service = Service.new)
          @service = service
        end

        def doc(path) = DocumentReference.new(path, self)
        def col(path) = CollectionReference.new(path, self)
        def col_group(id) = CollectionGroup.new(id, self)

        def get_all(*paths, &)
          return enum_for(:get_all, *paths) unless block_given?

          service.get_documents(paths.flatten.map { |p| p.respond_to?(:path) ? p.path : p }).each(&)
        end
        alias get_docs get_all
        alias get_documents get_all
        alias find get_all

        def batch
          batch = Batch.new(self)
          yield batch
          batch.commit
        end

        # Same retry shape as the real gem: a fresh Transaction per attempt,
        # created through Transaction.from_client with previous_transaction set.
        def transaction(max_retries: nil, commit_response: nil)
          max_retries = 5 unless max_retries.is_a?(Integer)
          attempt = 0
          transaction = Transaction.from_client(self)
          begin
            result = yield transaction
            transaction.commit
            result
          rescue Google::Cloud::AbortedError => e
            raise e if attempt >= max_retries

            attempt += 1
            transaction = Transaction.from_client(self, previous_transaction: transaction.transaction_id)
            retry
          rescue StandardError => e
            transaction.rollback
            raise e
          end
        end

        def read_only_transaction(read_time: nil)
          yield Transaction.from_client(self, read_time: read_time, read_only: true)
        end

        def bulk_writer = BulkWriter.new(self, service)
      end

      class DocumentReference
        attr_reader :document_path, :client

        def initialize(path, client)
          @document_path = path.to_s.split('/').reject(&:empty?).join('/')
          @client = client
        end

        def path = "projects/#{client.service.project}/databases/#{client.service.database}/documents/#{@document_path}"
        def get = client.get_all(document_path).first

        def create(data) = client.batch { |b| b.create(document_path, data) }

        # Same signature as the real gem: a positional Hash plus the merge: keyword.
        def set(data, merge: nil) = client.batch { |b| b.set(document_path, data, merge: merge) }

        def update(data, update_time: nil) = client.batch { |b| b.update(document_path, data) }
        def delete(exists: nil, update_time: nil) = client.batch { |b| b.delete(document_path) }

        def cols(read_time: nil, &block)
          cols = client.service.list_collections(document_path, read_time: read_time)
          cols.each(&block) if block
          cols.each
        end
        alias collections cols
        alias list_collections cols
      end

      class Query
        attr_reader :path, :client

        def initialize(path, client)
          @path = path
          @client = client
        end

        def get(&)
          return enum_for(:get) unless block_given?

          client.service.run_query(path, nil).each(&)
        end
        alias run get

        def aggregate_query = AggregateQuery.new(path, client, query: self)

        # The real Query keeps a StructuredQuery protobuf in #query.
        def query = Struct.new(:from).new([Struct.new(:collection_id).new(path.split('/').last)])
      end

      class CollectionGroup < Query
        def partitions(partition_count, read_time: nil)
          token = nil
          cursors = []
          loop do
            page = client.service.partition_query(path, query, partition_count - 1, token: token)
            cursors.concat(page.partitions)
            token = page.next_page_token
            break if token.empty?
          end
          cursors << nil
        end
      end

      class CollectionReference < Query
        def add(data = nil)
          doc = client.doc("#{path}/random-id")
          doc.create(data || {})
          doc
        end

        def list_documents(token: nil, max: nil, read_time: nil)
          parent, id = path.include?('/') ? path.split('/', 2) : ['', path]
          client.service.list_documents(parent, id).map { |p| client.doc(p) }
        end
      end

      class AggregateQuery
        attr_reader :parent_path, :client, :query

        def initialize(parent_path, client, query: nil)
          @parent_path = parent_path
          @client = client
          @query = query
        end

        def get(&)
          return enum_for(:get) unless block_given?

          client.service.run_aggregate_query(parent_path, nil).each(&)
        end
      end

      class Batch
        attr_reader :client

        def initialize(client)
          @client = client
          @writes = []
        end

        def create(path, data) = @writes << [:create, path, data]
        def set(path, data, merge: nil) = @writes << [:set, path, data, merge]
        def update(path, data) = @writes << [:update, path, data]
        def delete(path) = @writes << [:delete, path]
        def commit = client.service.commit(@writes)
      end

      class Transaction
        attr_reader :transaction_id, :client

        def self.from_client(client, previous_transaction: nil, read_time: nil, read_only: nil)
          new.tap do |t|
            t.instance_variable_set(:@client, client)
            t.instance_variable_set(:@previous_transaction, previous_transaction)
          end
        end

        def service = client.service

        def get_all(*docs, &)
          return enum_for(:get_all, *docs) unless block_given?

          paths = docs.flatten.map { |d| d.respond_to?(:document_path) ? d.document_path : d }
          service.get_documents(paths, transaction: transaction_or_create).each(&)
        end
        alias get_docs get_all
        alias get_documents get_all
        alias find get_all

        def get(obj, &)
          if obj.is_a?(String) || obj.is_a?(Symbol)
            parts = obj.to_s.split('/').reject(&:empty?)
            obj = parts.size.odd? ? client.col(parts.join('/')) : client.doc(parts.join('/'))
          end

          if obj.is_a?(DocumentReference)
            doc = get_all([obj]).first
            yield doc if block_given?
            return doc
          end

          return enum_for(:get, obj) unless block_given?

          service.run_query(obj.path, nil, transaction: transaction_or_create).each(&)
        end
        alias run get

        def get_aggregate(aggregate_query, &)
          return enum_for(:get_aggregate, aggregate_query) unless block_given?

          service.run_aggregate_query(aggregate_query.parent_path, nil, transaction: transaction_or_create)
                 .each(&)
        end

        def set(path, data, merge: nil) = writes << [:set, path, data]

        def commit
          @transaction_id ||= service.begin_transaction(nil)
          service.commit(writes, transaction: @transaction_id)
        end

        def rollback
          service.rollback(@transaction_id) if @transaction_id
        end

        private

        def writes = (@writes ||= [])
        # Same name as the real Transaction's private method.
        def transaction_or_create = (@transaction_id ||= service.begin_transaction(nil)) # rubocop:disable Naming/MemoizedInstanceVariableName
      end

      # The real BulkWriter hands operations to a scheduler that commits them in
      # batches on Concurrent::ThreadPoolExecutor threads. Here a plain Thread
      # plays that role; what matters is that the commit runs on another thread.
      #
      # Like the real one, it refuses a second write to a document until the
      # next flush (BatchWrite takes at most one write per document), and
      # commits at most MAX_BATCH_SIZE writes per batch.
      class BulkWriter
        MAX_BATCH_SIZE = 20

        def initialize(client, service)
          @client = client
          @service = service
          @operations = []
          @doc_paths = Set.new
        end

        def set(doc, data, merge: nil) = enqueue([:set, doc, data])
        def create(doc, data) = enqueue([:create, doc, data])

        def flush
          operations = @operations.shift(@operations.size)
          operations.each_slice(MAX_BATCH_SIZE) do |batch|
            Thread.new { BulkCommitBatch.new(@service, batch).commit }.join
          end
          @doc_paths.clear
        end

        def close = flush

        private

        def enqueue(write)
          path = write[1].respond_to?(:document_path) ? write[1].document_path : write[1].to_s
          raise BulkWriterError, 'Already contains mutations for this document' unless @doc_paths.add?(path)

          @operations << BulkWriterOperation.new(write, 10)
        end
      end

      class BulkWriterOperation
        attr_reader :write

        def initialize(write, retries)
          @write = write
          @retries = retries
        end
      end

      class BulkCommitBatch
        attr_reader :operations

        def initialize(service, operations)
          @service = service
          @operations = operations
        end

        def commit = @service.batch_write(@operations.map(&:write))
      end
    end
  end
end
