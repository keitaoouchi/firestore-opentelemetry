# 設計メモ

このgemの設計判断と、その理由を記録する。

## 利用者が触る面

次の3つだけにする。

1. **有効化**: `c.use 'OpenTelemetry::Instrumentation::Firestore'`。既存のFirestoreのコードは変えない。
2. **設定オプション**: `rpc_spans`、`peer_service`、`record_document_paths`。宣言には `OpenTelemetry::Instrumentation::Base.option` を使い、不正な値は警告を出して既定値に戻す（contrib共通の振る舞い）。
3. **手動API**: `attributes` / `context_with_attributes` / `with_attributes` の3つ組。

### 手動APIをこの形にした理由

- opentelemetry-ruby-contribで手動APIを持つ計装は、Redis、`OpenTelemetry::Helpers::Sql`（mysql2・pg・trilogy）、`OpenTelemetry::Common::HTTP::ClientContext`（HTTPクライアント9種）で、どれもこの3つ組を公開している。
- ブロックの間だけ状態が変わり、抜けると戻る形は、`I18n.with_locale` と同じRubyの定番。値はOTelの `Context` に載るので、スレッドやFiberをまたいでも混ざらない。
- 利用者の属性は、自動で付く属性より優先する（contribの約束）。
- `context_with_attributes` に属性を渡すときは `{ }` を省略できない。キーワード引数 `parent_context:` を持つため、括弧のないHashはキーワード引数と解釈される。contribの同名メソッドも同じ。

### 入れないもの

| 候補 | 理由 |
|---|---|
| `untraced { }` | `OpenTelemetry::Common::Utilities.untraced` が全計装に効く。 |
| ラムダを渡すオプション（フック） | contribの作者ガイドが、クリティカルパスで利用者のコードを動かす `:callable` オプションを避けるよう求めている。加工はCollector側で行う。 |

## 内部の構成

### Patch DSL（`lib/opentelemetry/instrumentation/firestore/patch.rb`）

計装対象は `patches.rb` に宣言として並べる。

```ruby
module Query
  extend Patch
  traces :get, :run, as: 'Query.Get', lazy: true, counts: 'gcp.firestore.doc_count'
end
```

- `alias` は定義時点のメソッド本体の複製なので、元の名前だけをprependで包んでも、別名からの呼び出しは計装を通らない。別名を並べて書く形にして、包み漏れを宣言の上で見えるようにした。
- `lazy: true` は「ブロックが無ければ `enum_for` で自分を返す」メソッド用。ブロック無しの呼び出しは素通しし、Enumeratorが回されたときだけスパンを開始する。
- `traced_methods` で宣言内容を取り出せる。上流追従の契約テストに使う予定。

### SpanRecorder

スパンの開始、共通属性、`rpc_spans` による切り替えを受け持つ。Java・Node.jsの公式実装にある `TraceUtil`（有効版と無効版の切り替え）は置かない。「installしなければprependされない」と「TracerProviderが無ければOTel APIがno-op」で、無効の状態が表現できるため。

### RPCスパン層を `Service` へのprependにした理由

gRPCクライアントには公式の拡張点 `interceptors` があるが、RESTクライアントには無い。`Service` を包めば、両方のトランスポートを1か所で覆える。

## 既知の課題

- contribの作者ガイドは、小さなメソッドやオブジェクトを増やさないよう求めている（計装される側の性能と、バックトレースの長さのため）。`define_method` と SpanRecorder の構成が許容範囲か、benchmark-ipsで測る。必要なら、生成するメソッドを `module_eval` の文字列定義に変える（Forwardableと同じ手法）。

## テストの二層

- **単体テスト**（`rake test`）: 偽のFirestore（`test/support/fake_firestore.rb`）に当てる。偽物は、本物の呼び出しの入れ子・alias・遅延Enumerator・引数の形だけを再現したもの。設計の探索と、速い回帰確認に使う。
- **統合テスト**（`rake test:integration`）: 本物の google-cloud-firestore を、Firestoreエミュレータに当てる。偽物と同じ定数を定義するため、別プロセスで動かす。

### エミュレータで確かめたこと（google-cloud-firestore 3.3.0）

- 操作スパンとRPCスパンの入れ子が、偽物で想定したとおりに出る（`DocumentReference.Set > Batch.Commit > Commit`、`DocumentReference.Get > BatchGetDocuments`）。
- ストリーミングRPCを `Enumerator` で包む方式は、本物のgRPCストリームでも成り立つ。`DocumentReference#get` が `.first` で列挙を途中で抜けても、RPCスパンは閉じる。
- `Service#host` は、利用者が指定しないと `nil` になる。その場合は、gapicクライアントの既定の接続先 `firestore.googleapis.com:443` を属性に入れる。
- `DocumentReference#set(data, merge: nil)` は、`set(name: 'Alice')` と波括弧を省くと、計装の有無にかかわらず `ArgumentError` になる（Ruby 3のキーワード引数の分離による）。偽物は当初これを受け付けていたので、本物と同じシグニチャーに直した。偽物を使う以上、こうしたずれは統合テストで拾うしかない。

## 上流への追従（案）

- `compatible` で最小バージョンを宣言する。
- Appraisalで、最小版と最新版の2点をテストする。最新版はRenovateで自動更新する。
- 毎晩、最新版でテストを回す（`.github/workflows/ci.yml` の `schedule`）。
- 契約テスト（`test/integration/patch_contract_test.rb`）で、`traced_methods` と本物のgemを突き合わせ、「対象メソッドが上流にまだ存在する」「計装対象の別名が上流で増えていない（`UnboundMethod#original_name` で検出）」を確かめる。引数の形の比較は未実装。
