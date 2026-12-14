# frozen_string_literal: true

require 'test_helper'

# Acceptance tests written from the user's point of view.
# Keeping this file easy to read is itself a design goal.
describe 'Using firestore-opentelemetry' do
  include SpanHelpers

  let(:instrumentation) { OpenTelemetry::Instrumentation::Firestore::Instrumentation.instance }
  let(:db) { Google::Cloud::Firestore::Client.new }
  let(:config) { {} }

  before do
    EXPORTER.reset
    instrumentation.instance_variable_set(:@installed, false)
    instrumentation.install(config)
  end

  describe 'once enabled, existing code emits spans unchanged' do
    it 'traces DocumentReference#get as an operation span with a child RPC span' do
      db.doc('users/alice').get

      get = span('DocumentReference.Get')
      rpc = span('BatchGetDocuments')
      _(child_of?(rpc, get)).must_equal true
      _(rpc.kind).must_equal :client
    end

    it 'produces the same span when called through an alias' do
      db.col('users').run { |_| }
      db.col('users').get { |_| }

      _(spans.map(&:name).count('Query.Get')).must_equal 2
    end

    it 'instruments a lazily returned Enumerator once, when it is iterated' do
      enum = db.col('users').get
      _(spans).must_be_empty

      enum.to_a
      _(spans.map(&:name)).must_equal ['RunQuery', 'Query.Get']
      _(span('Query.Get').attributes['gcp.firestore.doc_count']).must_equal 3
    end

    it 'runs the block given to Query#get inside the operation span, not the RPC span' do
      current = []
      db.col('users').get { |_| current << OpenTelemetry::Trace.current_span.name }

      _(current.uniq).must_equal ['Query.Get']
    end

    it 'parents Enumerator iteration to the span current when iteration starts' do
      tracer = OpenTelemetry.tracer_provider.tracer('test')
      enum = db.col('users').get
      tracer.in_span('caller') { enum.to_a }

      _(span('Query.Get').parent_span_id).must_equal span('caller').span_id
      _(span('RunQuery').parent_span_id).must_equal span('Query.Get').span_id
    end

    it 'returns an untouched Enumerator without adding foreign instance variables or methods' do
      enum = db.col('users').get

      _(enum.instance_variables).must_be_empty
      _(enum.singleton_methods).must_be_empty
    end

    it 'adds attributes identifying the database to every span' do
      db.doc('users/alice').get

      spans.each do |s|
        _(s.attributes['gcp.firestore.settings.project_id']).must_equal 'demo-project'
        _(s.attributes['gcp.firestore.settings.database_id']).must_equal '(default)'
        _(s.attributes['gcp.resource.name'])
          .must_equal '//firestore.googleapis.com/projects/demo-project/databases/(default)'
      end
    end

    it 'adds OpenTelemetry database semantic convention attributes' do
      db.doc('users/alice/notes/n1').get
      db.col('users').get.to_a

      get = span('DocumentReference.Get')
      _(get.attributes['db.system.name']).must_equal 'gcp.firestore'
      _(get.attributes['db.operation.name']).must_equal 'DocumentReference.Get'
      _(get.attributes['db.collection.name']).must_equal 'notes'
      _(span('Query.Get').attributes['db.collection.name']).must_equal 'users'

      rpc = span('BatchGetDocuments')
      _(rpc.attributes['db.system.name']).must_equal 'gcp.firestore'
      _(rpc.attributes['db.operation.name']).must_equal 'BatchGetDocuments'
    end

    it 'falls back to the default endpoint when no host is configured' do
      default_db = Google::Cloud::Firestore::Client.new(Google::Cloud::Firestore::Service.new(host: nil))
      default_db.doc('users/alice').get

      _(span('DocumentReference.Get').attributes['gcp.firestore.settings.host']).must_equal 'firestore.googleapis.com:443'
    end

    it 'normalizes portless, gRPC-scheme, and credentialed endpoints safely' do
      [
        ['custom.firestore.example.com', 'custom.firestore.example.com:443'],
        ['dns:///firestore.googleapis.com:443', 'firestore.googleapis.com:443'],
        ['https://user:secret@firestore.example.com/v1?x=1', 'firestore.example.com:443']
      ].each do |raw, expected|
        EXPORTER.reset
        custom_db = Google::Cloud::Firestore::Client.new(Google::Cloud::Firestore::Service.new(host: raw))
        custom_db.doc('users/alice').get

        _(span('DocumentReference.Get').attributes['gcp.firestore.settings.host']).must_equal expected
      end
    end

    it 'marks only the operation span ERROR when a block raises' do
      _ { db.col('users').get { raise 'user boom' } }.must_raise RuntimeError

      _(span('RunQuery').status.code).must_equal OpenTelemetry::Trace::Status::UNSET
      _(span('Query.Get').status.code).must_equal OpenTelemetry::Trace::Status::ERROR
      _(span('Query.Get').attributes['error.type']).must_equal 'RuntimeError'
    end

    it 'marks both spans ERROR when the upstream RPC fails during a lazy read' do
      db.service.fail_next(Google::Cloud::Error.new('UNAVAILABLE'))

      _ { db.col('users').get.to_a }.must_raise Google::Cloud::Error
      _(span('RunQuery').status.code).must_equal OpenTelemetry::Trace::Status::ERROR
      _(span('Query.Get').status.code).must_equal OpenTelemetry::Trace::Status::ERROR
    end

    it 'records a failed RPC and re-raises the error' do
      db.service.fail_next

      _ { db.doc('users/alice').get }.must_raise StandardError
      _(span('BatchGetDocuments').status.code).must_equal OpenTelemetry::Trace::Status::ERROR
      _(span('DocumentReference.Get').events.map(&:name)).must_include 'exception'
    end

    it 'names the error class, with its namespace, in error.type' do
      db.service.fail_next(Google::Cloud::Error.new('UNAVAILABLE'))

      error = _ { db.doc('users/alice').get }.must_raise StandardError
      %w[BatchGetDocuments DocumentReference.Get].each do |name|
        _(span(name).attributes['error.type']).must_equal error.class.name
      end
      _(error.class.name).must_include '::'
    end
  end

  describe 'with_attributes: adding contextual attributes' do
    it 'applies the attributes to every Firestore span inside the block' do
      OpenTelemetry::Instrumentation::Firestore.with_attributes('app.tenant_id' => 't-42') do
        db.doc('users/alice').set({ name: 'Alice' })
      end

      _(spans.map(&:name)).must_equal ['Commit', 'Batch.Commit', 'DocumentReference.Set']
      spans.each { |s| _(s.attributes['app.tenant_id']).must_equal 't-42' }
    end

    it 'merges nested attributes and restores the outer set on exit' do
      fs = OpenTelemetry::Instrumentation::Firestore
      fs.with_attributes('app.tenant_id' => 't-42') do
        fs.with_attributes('app.feature' => 'signup') { db.doc('users/a').get }
        db.doc('users/b').get
      end

      inner, outer = spans.select { |s| s.name == 'DocumentReference.Get' }
      _(inner.attributes.slice('app.tenant_id', 'app.feature'))
        .must_equal('app.tenant_id' => 't-42', 'app.feature' => 'signup')
      _(outer.attributes).wont_include 'app.feature'
    end

    it 'returns frozen attributes so callers cannot mutate shared Context state' do
      fs = OpenTelemetry::Instrumentation::Firestore
      _(fs.attributes).must_be :frozen?

      ctx = fs.context_with_attributes({ 'app.job' => 'nightly' })
      _(fs.attributes(ctx)).must_be :frozen?
    end

    it 'lets a context built with context_with_attributes be activated elsewhere' do
      fs = OpenTelemetry::Instrumentation::Firestore
      context = fs.context_with_attributes({ 'app.job' => 'nightly' })
      _(fs.attributes).must_be_empty

      OpenTelemetry::Context.with_current(context) { db.doc('users/alice').get }
      spans.each { |s| _(s.attributes['app.job']).must_equal 'nightly' }
    end

    it 'lets user attributes override generated ones, including db.operation.name and db.collection.name' do
      OpenTelemetry::Instrumentation::Firestore.with_attributes(
        'peer.service' => 'override',
        'db.operation.name' => 'custom.op',
        'db.collection.name' => 'custom.col'
      ) do
        db.doc('users/alice').get
      end
      spans.each do |s|
        _(s.attributes['peer.service']).must_equal 'override'
        _(s.attributes['db.operation.name']).must_equal 'custom.op'
      end
      _(span('DocumentReference.Get').attributes['db.collection.name']).must_equal 'custom.col'
    end
  end

  describe 'options' do
    describe 'peer_service' do
      let(:config) { { peer_service: 'firestore-main' } }

      it 'sets the peer.service attribute' do
        db.doc('users/alice').get
        spans.each { |s| _(s.attributes['peer.service']).must_equal 'firestore-main' }
      end
    end

    describe 'record_document_paths' do
      it 'omits document paths by default' do
        db.doc('users/alice').get
        _(span('DocumentReference.Get').attributes).wont_include 'gcp.firestore.document_path'
      end

      describe 'when true' do
        let(:config) { { record_document_paths: true } }

        it 'records the path on the operation span' do
          db.doc('users/alice').get
          _(span('DocumentReference.Get').attributes['gcp.firestore.document_path']).must_equal 'users/alice'
        end
      end
    end
  end
end
