# frozen_string_literal: true

require_relative 'integration_helper'

describe 'the real google-cloud-firestore on the emulator' do
  include IntegrationHelpers

  before do
    db.doc("#{collection}/alice").set({ name: 'Alice' })
    db.doc("#{collection}/bob").set({ name: 'Bob' })
    EXPORTER.reset
  end

  it 'nests DocumentReference#set as operation > Batch.Commit > Commit RPC' do
    db.doc("#{collection}/carol").set({ name: 'Carol' })

    _(span_names).must_equal ['Commit', 'Batch.Commit', 'DocumentReference.Set']
    _(child_of?(span('Commit'), span('Batch.Commit'))).must_equal true
    _(child_of?(span('Batch.Commit'), span('DocumentReference.Set'))).must_equal true
  end

  it 'closes the RPC span under DocumentReference#get even though it stops iterating early' do
    _(db.doc("#{collection}/alice").get[:name]).must_equal 'Alice'

    _(span_names).must_equal ['BatchGetDocuments', 'DocumentReference.Get']
    _(child_of?(span('BatchGetDocuments'), span('DocumentReference.Get'))).must_equal true
  end

  it 'instruments the lazy Query#get Enumerator once and records the document count' do
    enum = db.col(collection).get
    _(spans).must_be_empty

    _(enum.map { |d| d[:name] }.sort).must_equal %w[Alice Bob]
    _(span_names).must_equal ['RunQuery', 'Query.Get']
    _(span('Query.Get').attributes['gcp.firestore.doc_count']).must_equal 2
  end

  it 'produces the same span for the Query#run alias' do
    db.col(collection).run { |_| }
    _(span_names).must_equal ['RunQuery', 'Query.Get']
  end

  it 'builds common attributes from the Service settings' do
    db.doc("#{collection}/alice").get

    attrs = span('DocumentReference.Get').attributes
    _(attrs['gcp.firestore.settings.project_id']).must_equal 'demo-project'
    _(attrs['gcp.firestore.settings.database_id']).must_equal '(default)'
    _(attrs['gcp.firestore.settings.host']).must_equal ENV.fetch('FIRESTORE_EMULATOR_HOST')
  end

  it 'derives db.collection.name from the real DocumentReference and Query' do
    db.doc("#{collection}/alice").get
    db.col(collection).get.to_a

    _(span('DocumentReference.Get').attributes['db.collection.name']).must_equal collection
    _(span('Query.Get').attributes['db.collection.name']).must_equal collection
    _(span('RunQuery').attributes['db.system.name']).must_equal 'gcp.firestore'
  end

  it 'applies with_attributes to every span on the real call path' do
    OpenTelemetry::Instrumentation::Firestore.with_attributes('app.tenant_id' => 't-42') do
      db.doc("#{collection}/alice").get
    end
    spans.each { |s| _(s.attributes['app.tenant_id']).must_equal 't-42' }
  end
end

describe 'the rest of the instrumented surface on the emulator' do
  include IntegrationHelpers

  before do
    db.doc("#{collection}/alice").set({ name: 'Alice', age: 30 })
    EXPORTER.reset
  end

  it 'traces create, update, delete and subcollection listing' do
    ref = db.doc("#{collection}/carol")
    ref.create({ name: 'Carol' })
    ref.update({ name: 'Caroline' })
    ref.col('notes').add({ text: 'hi' })
    ref.cols.to_a
    ref.delete

    names = spans.map(&:name)
    %w[DocumentReference.Create DocumentReference.Update CollectionReference.Add
       DocumentReference.ListCollections ListCollectionIds DocumentReference.Delete].each do |name|
      _(names).must_include name
    end
    _(names.count('DocumentReference.ListCollections')).must_equal 1
  end

  it 'traces list_documents' do
    db.col(collection).list_documents.to_a
    _(child_of?(span('ListDocuments'), span('CollectionReference.ListDocuments'))).must_equal true
  end

  it 'traces aggregate queries' do
    _(db.col(collection).aggregate_query.add_count.get.first.get).must_equal 1
    _(child_of?(span('RunAggregationQuery'), span('AggregationQuery.Get'))).must_equal true
    _(span('AggregationQuery.Get').attributes['db.collection.name']).must_equal collection
  end

  it 'nests transaction reads and the commit under Transaction.Run' do
    db.transaction do |tx|
      tx.get("#{collection}/alice")
      tx.get(db.col(collection)).to_a
      tx.get_aggregate(db.col(collection).aggregate_query.add_count).to_a
      tx.set("#{collection}/bob", { name: 'Bob' })
    end

    run = span('Transaction.Run')
    _(run.attributes['gcp.firestore.transaction_type']).must_equal 'READ_WRITE'
    _(run.attributes['gcp.firestore.attempts_allowed']).must_equal 6
    %w[Transaction.Get.Document Transaction.Get.Query Transaction.Get.AggregationQuery Transaction.Commit].each do |name|
      _(child_of?(span(name), run)).must_equal true, "#{name} is not a child of Transaction.Run"
    end
    _(span_names).wont_include 'Transaction.Get.Documents'
  end

  it 'records relative document paths when record_document_paths is enabled' do
    inst = OpenTelemetry::Instrumentation::Firestore::Instrumentation.instance
    inst.instance_variable_set(:@installed, false)
    inst.install(record_document_paths: true)
    EXPORTER.reset

    db.doc("#{collection}/alice").get
    _(span('DocumentReference.Get').attributes['gcp.firestore.document_path']).must_equal "#{collection}/alice"
  ensure
    inst.instance_variable_set(:@installed, false)
    inst.install({})
  end

  it 'traces the rollback when the transaction block raises' do
    _ { db.transaction { |tx| tx.get("#{collection}/alice") && raise('boom') } }.must_raise RuntimeError
    _(child_of?(span('Transaction.Rollback'), span('Transaction.Run'))).must_equal true
  end

  it 'parents BulkWriter commits on the scheduler thread to the enqueuing span' do
    tracer = OpenTelemetry.tracer_provider.tracer('app')
    writer = db.bulk_writer
    tracer.in_span('import') do
      writer.set("#{collection}/bulk1", { n: 1 })
      writer.flush
    end
    writer.close

    commit = span('BulkWriter.Commit')
    _(child_of?(commit, span('import'))).must_equal true
    _(child_of?(span('BatchWrite'), commit)).must_equal true
  end
end
