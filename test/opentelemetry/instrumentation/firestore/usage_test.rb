# frozen_string_literal: true

require 'test_helper'

# 利用者から見た「書きごこち」を、そのまま受け入れテストにしたもの。
# このファイルが読みやすいこと自体が、設計の目標である。
describe 'firestore-opentelemetry の使い方' do
  include SpanHelpers

  let(:instrumentation) { OpenTelemetry::Instrumentation::Firestore::Instrumentation.instance }
  let(:db) { Google::Cloud::Firestore::Client.new }
  let(:config) { {} }

  before do
    EXPORTER.reset
    instrumentation.instance_variable_set(:@installed, false)
    instrumentation.install(config)
  end

  describe '有効化するだけで、既存コードを変えずにスパンが出る' do
    it 'DocumentReference#get が操作スパンになり、その下にRPCスパンが付く' do
      db.doc('users/alice').get

      get = span('DocumentReference.Get')
      rpc = span('BatchGetDocuments')
      _(child_of?(rpc, get)).must_equal true
      _(rpc.kind).must_equal :client
    end

    it '別名（alias）で呼んでも同じスパンになる' do
      db.col('users').run { |_| }
      db.col('users').get { |_| }

      _(spans.map(&:name).count('Query.Get')).must_equal 2
    end

    it 'ブロックなしで返る遅延Enumeratorは、回したときに1回だけ計装される' do
      enum = db.col('users').get
      _(spans).must_be_empty

      enum.to_a
      _(spans.map(&:name)).must_equal ['RunQuery', 'Query.Get']
      _(span('Query.Get').attributes['gcp.firestore.doc_count']).must_equal 3
    end

    it '全スパンにデータベースを特定する共通属性が付く' do
      db.doc('users/alice').get

      spans.each do |s|
        _(s.attributes['gcp.firestore.settings.project_id']).must_equal 'demo-project'
        _(s.attributes['gcp.firestore.settings.database_id']).must_equal '(default)'
        _(s.attributes['gcp.resource.name'])
          .must_equal '//firestore.googleapis.com/projects/demo-project/databases/(default)'
      end
    end

    it 'host を指定していないとき（本物の既定）は、既定のエンドポイントを属性に入れる' do
      db = Google::Cloud::Firestore::Client.new(Google::Cloud::Firestore::Service.new(host: nil))
      db.doc('users/alice').get

      _(span('DocumentReference.Get').attributes['gcp.firestore.settings.host']).must_equal 'firestore.googleapis.com:443'
    end

    it 'RPCが失敗したら、例外を記録してそのまま再送出する' do
      db.service.fail_next = true

      _ { db.doc('users/alice').get }.must_raise StandardError
      _(span('BatchGetDocuments').status.code).must_equal OpenTelemetry::Trace::Status::ERROR
      _(span('DocumentReference.Get').events.map(&:name)).must_include 'exception'
    end
  end

  describe 'with_attributes: 利用者が文脈の属性を足す' do
    it 'ブロック内で起きたFirestoreのスパン全部に属性が付く' do
      OpenTelemetry::Instrumentation::Firestore.with_attributes('app.tenant_id' => 't-42') do
        db.doc('users/alice').set({ name: 'Alice' })
      end

      _(spans.map(&:name)).must_equal ['Commit', 'Batch.Commit', 'DocumentReference.Set']
      spans.each { |s| _(s.attributes['app.tenant_id']).must_equal 't-42' }
    end

    it '入れ子にすると内側でマージされ、抜けると元に戻る' do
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
    it 'context_with_attributes で作ったコンテキストを、後から別の場所で有効にできる' do
      fs = OpenTelemetry::Instrumentation::Firestore
      context = fs.context_with_attributes({ 'app.job' => 'nightly' })
      _(fs.attributes).must_be_empty

      OpenTelemetry::Context.with_current(context) { db.doc('users/alice').get }
      spans.each { |s| _(s.attributes['app.job']).must_equal 'nightly' }
    end

    it '利用者の属性は、自動で付く属性より優先される（contribの約束）' do
      OpenTelemetry::Instrumentation::Firestore.with_attributes('peer.service' => 'override') do
        db.doc('users/alice').get
      end
      spans.each { |s| _(s.attributes['peer.service']).must_equal 'override' }
    end
  end

  describe 'オプション' do
    describe 'rpc_spans: :event' do
      let(:config) { { rpc_spans: :event } }

      it 'RPCを子スパンにせず、操作スパン上のイベントとして記録する' do
        db.col('users').get.to_a

        _(spans.map(&:name)).must_equal ['Query.Get']
        _(span('Query.Get').events.map(&:name))
          .must_equal ['Firestore.RunQuery: Start', 'Firestore.RunQuery: Completed']
      end
    end

    describe 'peer_service' do
      let(:config) { { peer_service: 'firestore-main' } }

      it 'peer.service 属性に入る' do
        db.doc('users/alice').get
        spans.each { |s| _(s.attributes['peer.service']).must_equal 'firestore-main' }
      end
    end

    describe 'record_document_paths' do
      it '既定ではドキュメントパスを記録しない' do
        db.doc('users/alice').get
        _(span('DocumentReference.Get').attributes).wont_include 'gcp.firestore.document_path'
      end

      describe 'true のとき' do
        let(:config) { { record_document_paths: true } }

        it '操作スパンにパスを記録する' do
          db.doc('users/alice').get
          _(span('DocumentReference.Get').attributes['gcp.firestore.document_path']).must_equal 'users/alice'
        end
      end
    end

    it '不正な値は既定値に戻る（contrib共通の振る舞い）' do
      instrumentation.instance_variable_set(:@installed, false)
      instrumentation.install(rpc_spans: :bogus)
      _(instrumentation.config[:rpc_spans]).must_equal :span
    end
  end
end
