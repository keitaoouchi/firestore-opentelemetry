# frozen_string_literal: true

require 'test_helper'

describe 'instrumented operations' do
  include SpanHelpers

  let(:instrumentation) { OpenTelemetry::Instrumentation::Firestore::Instrumentation.instance }
  let(:db) { Google::Cloud::Firestore::Client.new }

  before do
    EXPORTER.reset
    instrumentation.instance_variable_set(:@installed, false)
    instrumentation.install({})
  end

  describe 'documents' do
    it 'traces create, update and delete down to the Commit RPC' do
      db.doc('users/alice').create({ name: 'Alice' })
      db.doc('users/alice').update({ name: 'Alicia' })
      db.doc('users/alice').delete

      roots = spans.select { |s| s.parent_span_id == OpenTelemetry::Trace::INVALID_SPAN_ID }
      _(roots.map(&:name)).must_equal %w[DocumentReference.Create DocumentReference.Update DocumentReference.Delete]
      _(spans.map(&:name).count('Commit')).must_equal 3
    end

    it 'traces listing subcollections through every alias' do
      db.doc('users/alice').cols.to_a
      db.doc('users/alice').collections.to_a
      db.doc('users/alice').list_collections { |_| }

      _(spans.map(&:name).count('DocumentReference.ListCollections')).must_equal 3
      _(child_of?(span('ListCollectionIds'), span('DocumentReference.ListCollections'))).must_equal true
    end
  end

  describe 'collections' do
    it 'nests CollectionReference.Add over the DocumentReference.Create it delegates to' do
      db.col('users').add({ name: 'Alice' })

      _(spans.map(&:name)).must_equal ['Commit', 'Batch.Commit', 'DocumentReference.Create', 'CollectionReference.Add']
    end

    it 'traces list_documents' do
      db.col('users').list_documents

      _(spans.map(&:name)).must_equal ['ListDocuments', 'CollectionReference.ListDocuments']
    end
  end

  describe 'aggregate queries' do
    it 'traces the lazy AggregateQuery#get once, when iterated' do
      enum = db.col('users').aggregate_query.get
      _(spans).must_be_empty

      enum.to_a
      _(spans.map(&:name)).must_equal ['RunAggregationQuery', 'AggregationQuery.Get']
      _(span('AggregationQuery.Get').attributes['db.collection.name']).must_equal 'users'
    end

    it 'extracts db.collection.name when AggregateQuery#query is a StructuredQuery proto (v2.13 shape)' do
      structured_query = db.col('users').query
      agg = Google::Cloud::Firestore::AggregateQuery.new('users', db, query: structured_query)
      agg.get.to_a

      _(span('AggregationQuery.Get').attributes['db.collection.name']).must_equal 'users'
    end
  end

  describe 'partition queries' do
    it 'wraps every page of PartitionQuery RPCs in one PartitionQuery operation' do
      partitions = db.col_group('users').partitions(3)

      _(partitions.size).must_equal 3
      operation = spans.find { |s| s.name == 'PartitionQuery' && s.kind == :internal }
      rpcs = spans.select { |s| s.name == 'PartitionQuery' && s.kind == :client }
      _(rpcs.size).must_equal 2
      _(rpcs.all? { |rpc| child_of?(rpc, operation) }).must_equal true
    end
  end

  describe 'transactions' do
    it 'wraps the whole transaction in Transaction.Run, with reads and the commit inside it' do
      db.transaction do |tx|
        tx.get('users/alice')
        tx.get(db.col('users')).to_a
        tx.get_aggregate(db.col('users').aggregate_query).to_a
        tx.set('users/bob', { name: 'Bob' })
      end

      run = span('Transaction.Run')
      %w[Transaction.Get.Document Transaction.Get.Query Transaction.Get.AggregationQuery Transaction.Commit].each do |name|
        _(child_of?(span(name), run)).must_equal true, "#{name} is not a child of Transaction.Run"
      end
      _(span('Transaction.Get.AggregationQuery').attributes['db.collection.name']).must_equal 'users'
    end

    it 'records nested transactions, nested block reads, and leading-slash document paths' do
      instrumentation.instance_variable_set(:@installed, false)
      instrumentation.install(record_document_paths: true)
      EXPORTER.reset

      db.transaction do |tx|
        tx.get('/users/alice')
        tx.get(db.col('users')) { |_| tx.get('users/bob') }
        db.read_only_transaction { |ro| ro.get('users/carol') }
      end

      tx_runs = spans.select { |s| s.name == 'Transaction.Run' }
      _(tx_runs.size).must_equal 2
      _(child_of?(tx_runs.first, tx_runs.last)).must_equal true

      doc_gets = spans.select { |s| s.name == 'Transaction.Get.Document' }
      _(doc_gets.size).must_equal 5
      _(doc_gets[0].attributes['db.collection.name']).must_equal 'users'
      _(doc_gets[0].attributes['gcp.firestore.document_path']).must_equal 'users/alice'
      _(doc_gets[0].attributes['gcp.firestore.doc_count']).must_equal 1
      _(child_of?(doc_gets[1], span('Transaction.Get.Query'))).must_equal true
      _(child_of?(doc_gets[4], tx_runs.first)).must_equal true
    end

    it 'does not nest Transaction.Get.Documents under the Transaction.Get.Document it delegates to' do
      db.transaction { |tx| tx.get('users/alice') }

      _(spans.map(&:name)).wont_include 'Transaction.Get.Documents'
      _(child_of?(span('BatchGetDocuments'), span('Transaction.Get.Document'))).must_equal true
    end

    it 'traces get_all through its aliases as Transaction.Get.Documents' do
      db.transaction do |tx|
        tx.get_all('users/a', 'users/b').to_a
        tx.find('users/c').to_a
      end

      _(spans.map(&:name).count('Transaction.Get.Documents')).must_equal 2
    end

    it 'traces retried transaction commits under Transaction.Run' do
      db.service.fail_next(Google::Cloud::AbortedError.new('ABORTED'), count: 2)

      db.transaction { |tx| tx.set('users/bob', { name: 'Bob' }) }

      run = span('Transaction.Run')
      commits = spans.select { |s| s.name == 'Transaction.Commit' }
      _(commits.size).must_equal 3
      _(commits.all? { |c| child_of?(c, run) }).must_equal true
    end

    it 'traces the rollback when the block raises' do
      _ { db.transaction { |tx| tx.get('users/alice') && raise('boom') } }.must_raise RuntimeError

      _(child_of?(span('Transaction.Rollback'), span('Transaction.Run'))).must_equal true
      _(span('Transaction.Run').status.code).must_equal OpenTelemetry::Trace::Status::ERROR
    end

    it 'traces read-only transactions as Transaction.Run' do
      db.read_only_transaction { |tx| tx.get('users/alice') }

      _(child_of?(span('Transaction.Get.Document'), span('Transaction.Run'))).must_equal true
    end
  end

  describe 'BulkWriter' do
    it 'emits BatchWrite RPC spans only without BulkWriter.Commit' do
      tracer = OpenTelemetry.tracer_provider.tracer('app')
      tracer.in_span('import') do
        writer = db.bulk_writer
        writer.set('users/a', { n: 1 })
        writer.flush
      end

      _(spans.map(&:name)).wont_include 'BulkWriter.Commit'
      _(span('BatchWrite').kind).must_equal :client
      _(span('BatchWrite').parent_span_id).must_equal OpenTelemetry::Trace::INVALID_SPAN_ID
    end
  end
end
