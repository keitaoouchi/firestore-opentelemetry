# firestore-opentelemetry

OpenTelemetry instrumentation for [google-cloud-firestore](https://github.com/googleapis/google-cloud-ruby/tree/main/google-cloud-firestore).

> Status: early development. Tested against google-cloud-firestore 2.13 and 3.3 on the Firestore emulator.

> Development happens in the [firestore-opentelemetry](https://github.com/keitaoouchi/firestore-opentelemetry) monorepo, next to the Ruby,
> Python and PHP packages. Its `ruby/` directory is mirrored, read-only, to
> [firestore-opentelemetry-ruby](https://github.com/keitaoouchi/firestore-opentelemetry-ruby). Please open issues and pull requests in the monorepo.

> Note on namespaces: this gem defines `OpenTelemetry::Instrumentation::Firestore` to match the
> opentelemetry-ruby-contrib convention. It cannot be installed alongside an official
> `opentelemetry-instrumentation-firestore` gem if one is published in the future.

It emits two layers of spans, using the same span names and `gcp.firestore.*` attributes
as the official Java and Node.js clients:

```
DocumentReference.Set          (internal)  operation span: one per public API call
└─ Batch.Commit                (internal)
   └─ Commit                   (client)    RPC span: one per request, gRPC or REST
```

## Requirements

- Ruby 3.3 or later
- google-cloud-firestore 2.13.0 or later

## Installation

```sh
bundle add firestore-opentelemetry
```

## Usage

```ruby
require 'opentelemetry/sdk'
require 'firestore-opentelemetry'

OpenTelemetry::SDK.configure do |c|
  c.use 'OpenTelemetry::Instrumentation::Firestore'
end
```

Your Firestore code does not change.

For a runnable example that sends traces to Grafana Tempo, see
[examples/](https://github.com/keitaoouchi/firestore-opentelemetry/tree/main/examples) in the monorepo.

### Options

| Option | Default | Description |
|---|---|---|
| `peer_service` | `nil` | Value for the `peer.service` attribute. |
| `record_document_paths` | `false` | Adds `gcp.firestore.document_path` to document operations. Off by default because paths often contain user IDs. |

Disable with `OTEL_RUBY_INSTRUMENTATION_FIRESTORE_ENABLED=false`.

### Adding attributes

Same shape as the Redis, SQL and HTTP client instrumentations in opentelemetry-ruby-contrib:

```ruby
fs = OpenTelemetry::Instrumentation::Firestore

fs.with_attributes('app.tenant_id' => tenant.id) do
  db.doc("users/#{id}").get   # every Firestore span in this block gets app.tenant_id
end

# Carry attributes to another thread or job
context = fs.context_with_attributes({ 'app.job' => 'nightly' })
OpenTelemetry::Context.with_current(context) { ... }
```

User-supplied attributes take precedence over generated ones.

## What gets traced

| Span | Kind | Methods |
|---|---|---|
| `DocumentReference.Get` / `.Create` / `.Set` / `.Update` / `.Delete` | internal | `DocumentReference#get`, `#create`, `#set`, `#update`, `#delete` |
| `DocumentReference.ListCollections` | internal | `DocumentReference#cols` (`#collections`, `#list_collections`) |
| `CollectionReference.Add` / `.ListDocuments` | internal | `CollectionReference#add`, `#list_documents` |
| `Query.Get` | internal | `Query#get` (`#run`), when the results are iterated |
| `AggregationQuery.Get` | internal | `AggregateQuery#get`, when the results are iterated |
| `PartitionQuery` | internal | `CollectionGroup#partitions` |
| `Batch.Commit` | internal | `Batch#commit` |
| `Transaction.Run` | internal | `Client#transaction`, `Client#read_only_transaction` |
| `Transaction.Get.Document` / `.Query` / `.Documents` / `.AggregationQuery` | internal | `Transaction#get` (`#run`), `#get_all` (and aliases), `#get_aggregate` |
| `Transaction.Commit` / `.Rollback` | internal | `Transaction#commit`, `#rollback` |
| `BatchGetDocuments`, `RunQuery`, `RunAggregationQuery`, `ListDocuments`, `ListCollectionIds`, `PartitionQuery`, `BeginTransaction`, `Commit`, `Rollback`, `BatchWrite` | client | every RPC (including `BulkWriter` `BatchWrite` calls) |

Which operations get a span, and why, is decided for all languages at once; see
[Supported operations](https://github.com/keitaoouchi/firestore-opentelemetry#supported-operations). The internal
`PartitionQuery` span holds one client span of the same name per page of partitions.

`BulkWriter` emits `BatchWrite` RPC spans only (no `BulkWriter.Commit` operation span or cross-thread
context propagation). Lazy `Enumerator` calls (`Query#get` without a block) emit spans when iterated
via `#each` / `#to_a` / `#map`; external `Fiber` iteration (`#next` / `#peek`) is out of scope.

## Attributes

| Attribute | Spans | Value |
|---|---|---|
| `db.system.name` | all | `gcp.firestore` |
| `db.operation.name` | all | the span name, e.g. `DocumentReference.Get` or `RunQuery` |
| `db.collection.name` | document and query operations | the collection ID, e.g. `notes` for `users/alice/notes/n1` |
| `gcp.resource.name` | all | `//firestore.googleapis.com/projects/{project}/databases/{database}` |
| `gcp.firestore.settings.project_id` / `.database_id` / `.host` | all | from the client's settings |
| `gcp.firestore.doc_count` | `Query.Get`, `Transaction.Get.*` | documents returned |
| `gcp.firestore.response_count` | streaming RPC spans | responses received |
| `gcp.firestore.document_path` | document operations | only with `record_document_paths: true` |
| `peer.service` | all | only with `peer_service` set |
| `error.type` | failed spans | the exception's class |

The database semantic conventions don't define Firestore yet; see [docs/design.md](docs/design.md#database-semantic-conventions)
for how the `db.*` values were chosen.

## Development

```sh
bundle exec rake test        # unit tests against a fake Firestore (no emulator needed)
bundle exec rubocop          # lint; `bundle exec rake` runs the unit tests and RuboCop

# integration tests against the real gem and the Firestore emulator
npx firebase-tools setup:emulators:firestore
java -jar ~/.cache/firebase/emulators/cloud-firestore-emulator-*.jar --host=127.0.0.1 --port=8086 &
bundle exec appraisal install
FIRESTORE_EMULATOR_HOST=127.0.0.1:8086 bundle exec appraisal rake test:integration
```

[Appraisal](https://github.com/thoughtbot/appraisal) runs the integration suite against the oldest
and the newest supported google-cloud-firestore, and Renovate bumps the newest. The suite includes a
patch contract test: it checks that every method the instrumentation wraps still exists upstream, and
that upstream has not added an alias that would bypass the instrumentation. CI also runs nightly.

## Design

Design notes: [docs/design.md](docs/design.md)

## License

Apache-2.0
