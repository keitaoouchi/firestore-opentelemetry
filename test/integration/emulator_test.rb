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

  it 'applies with_attributes to every span on the real call path' do
    OpenTelemetry::Instrumentation::Firestore.with_attributes('app.tenant_id' => 't-42') do
      db.doc("#{collection}/alice").get
    end
    spans.each { |s| _(s.attributes['app.tenant_id']).must_equal 't-42' }
  end
end
