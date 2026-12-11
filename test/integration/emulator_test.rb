# frozen_string_literal: true

require_relative 'integration_helper'

describe '本物の google-cloud-firestore（エミュレータ）' do
  include IntegrationHelpers

  before do
    db.doc("#{collection}/alice").set({ name: 'Alice' })
    db.doc("#{collection}/bob").set({ name: 'Bob' })
    EXPORTER.reset
  end

  it 'DocumentReference#set は 操作 > Batch.Commit > Commit RPC の3段になる' do
    db.doc("#{collection}/carol").set({ name: 'Carol' })

    _(span_names).must_equal ['Commit', 'Batch.Commit', 'DocumentReference.Set']
    _(child_of?(span('Commit'), span('Batch.Commit'))).must_equal true
    _(child_of?(span('Batch.Commit'), span('DocumentReference.Set'))).must_equal true
  end

  it 'DocumentReference#get は途中で列挙を抜けても、RPCスパンが閉じて親子になる' do
    _(db.doc("#{collection}/alice").get[:name]).must_equal 'Alice'

    _(span_names).must_equal ['BatchGetDocuments', 'DocumentReference.Get']
    _(child_of?(span('BatchGetDocuments'), span('DocumentReference.Get'))).must_equal true
  end

  it 'Query#get の遅延Enumeratorは、回したときに1回だけ計装され、件数が付く' do
    enum = db.col(collection).get
    _(spans).must_be_empty

    _(enum.map { |d| d[:name] }.sort).must_equal %w[Alice Bob]
    _(span_names).must_equal ['RunQuery', 'Query.Get']
    _(span('Query.Get').attributes['gcp.firestore.doc_count']).must_equal 2
  end

  it '別名 Query#run も同じスパンになる' do
    db.col(collection).run { |_| }
    _(span_names).must_equal ['RunQuery', 'Query.Get']
  end

  it '共通属性は Service の設定から組み立てられる' do
    db.doc("#{collection}/alice").get

    attrs = span('DocumentReference.Get').attributes
    _(attrs['gcp.firestore.settings.project_id']).must_equal 'demo-project'
    _(attrs['gcp.firestore.settings.database_id']).must_equal '(default)'
    _(attrs['gcp.firestore.settings.host']).must_equal ENV.fetch('FIRESTORE_EMULATOR_HOST')
  end

  it 'with_attributes の属性が、本物の呼び出し経路でも全スパンに付く' do
    OpenTelemetry::Instrumentation::Firestore.with_attributes('app.tenant_id' => 't-42') do
      db.doc("#{collection}/alice").get
    end
    spans.each { |s| _(s.attributes['app.tenant_id']).must_equal 't-42' }
  end
end
