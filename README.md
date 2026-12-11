# firestore-opentelemetry

OpenTelemetry instrumentation for [google-cloud-firestore](https://github.com/googleapis/google-cloud-ruby/tree/main/google-cloud-firestore).

> Status: design spike. The tests currently run against a fake Firestore that mirrors the real call structure.

It emits two layers of spans, using the same span names and `gcp.firestore.*` attributes
as the official Java and Node.js clients:

```
DocumentReference.Get          (internal)  operation span: one per public API call
└─ BatchGetDocuments           (client)    RPC span: one per request, gRPC or REST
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

### Options

| Option | Default | Description |
|---|---|---|
| `rpc_spans` | `:span` | `:span` emits RPCs as child spans. `:event` records them as events on the operation span, like the Node.js client. |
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

## Design

Design notes (Japanese): [docs/design.ja.md](docs/design.ja.md)

## License

Apache-2.0
