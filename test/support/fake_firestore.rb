# frozen_string_literal: true

# A stand-in for google-cloud-firestore that reproduces only its call structure.
# It keeps the parts that instrumentation tends to get wrong identical to the real
# gem: the call nesting (DocumentReference#get -> Client#get_all ->
# Service#get_documents, etc.), aliases, and lazily returned Enumerators.
module Google
  module Cloud
    module Firestore
      VERSION = '3.3.0'

      class Service
        attr_reader :project, :database, :host
        attr_accessor :fail_next

        def initialize(project: 'demo-project', database: '(default)', host: 'firestore.googleapis.com:443')
          @project = project
          @database = database
          @host = host
        end

        def get_documents(paths)
          raise_if_requested
          paths.map { |path| { path: path } }.each
        end

        def run_query(parent, _query)
          raise_if_requested
          Array.new(3) { |i| { path: "#{parent}/doc#{i}" } }.each
        end

        def commit(writes)
          raise_if_requested
          { write_count: writes.size }
        end

        private

        def raise_if_requested
          return unless fail_next

          self.fail_next = false
          raise StandardError, 'UNAVAILABLE'
        end
      end

      class Client
        attr_reader :service

        def initialize(service = Service.new)
          @service = service
        end

        def doc(path) = DocumentReference.new(path, self)
        def col(path) = Query.new(path, self)

        def get_all(*paths)
          return enum_for(:get_all, *paths) unless block_given?

          service.get_documents(paths.flatten).each { |doc| yield doc }
        end
        alias get_docs get_all
        alias find get_all

        def batch
          batch = Batch.new(self)
          yield batch
          batch.commit
        end
      end

      class DocumentReference
        attr_reader :path, :client

        def initialize(path, client)
          @path = path
          @client = client
        end

        def get = client.get_all(path).first
        # Same signature as the real gem: a positional Hash plus the merge: keyword.
        def set(data, merge: nil) = client.batch { |b| b.set(path, data, merge: merge) }
      end

      class Query
        attr_reader :path, :client

        def initialize(path, client)
          @path = path
          @client = client
        end

        def get
          return enum_for(:get) unless block_given?

          client.service.run_query(path, nil).each { |doc| yield doc }
        end
        alias run get
      end

      class Batch
        attr_reader :client

        def initialize(client)
          @client = client
          @writes = []
        end

        def set(path, data, merge: nil) = @writes << [path, data, merge]
        def commit = client.service.commit(@writes)
      end
    end
  end
end
