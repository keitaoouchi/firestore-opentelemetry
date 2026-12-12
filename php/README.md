# firestore-opentelemetry (PHP)

OpenTelemetry auto-instrumentation for [google/cloud-firestore](https://github.com/googleapis/google-cloud-php-firestore).

> Status: early development. Tested against google/cloud-firestore 2.0.0 and the latest 2.x,
> with a fake transport, and on the Firestore emulator over gRPC.

> Development happens in the [firestore-opentelemetry](https://github.com/keitaoouchi/firestore-opentelemetry) monorepo, next to the Ruby,
> Python and PHP packages. Its `php/` directory is mirrored, read-only, to
> [firestore-opentelemetry-php](https://github.com/keitaoouchi/firestore-opentelemetry-php). Please open issues and pull requests in the monorepo.

It emits two layers of spans, using the same span names and `gcp.firestore.*` attributes
as the official Java and Node.js clients:

```
DocumentReference.Set          (internal)  operation span: one per public API call
└─ Batch.Commit                (internal)
   └─ Commit                   (client)    RPC span: one per request attempt
```

## Requirements

- PHP 8.2 or later
- The [`opentelemetry` extension](https://github.com/open-telemetry/opentelemetry-php-instrumentation), which provides the hooks
- google/cloud-firestore 2.x (which itself needs the `grpc` extension)

## Usage

```sh
pie install open-telemetry/ext-opentelemetry
composer require keitaoouchi/firestore-opentelemetry open-telemetry/sdk open-telemetry/exporter-otlp

OTEL_PHP_AUTOLOAD_ENABLED=true OTEL_SERVICE_NAME=checkout php app.php
```

Your Firestore code does not change. Like the instrumentations in
[opentelemetry-php-contrib](https://github.com/open-telemetry/opentelemetry-php-contrib),
the package registers itself through Composer's autoloader, and the SDK picks it up when
`OTEL_PHP_AUTOLOAD_ENABLED=true`.

If you build the SDK yourself instead, register it directly:

```php
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\ConfigurationRegistry;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\Context;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\ExtensionHookManager;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreInstrumentation;

(new FirestoreInstrumentation())->register(
    new ExtensionHookManager(),
    new ConfigurationRegistry(),   // empty: the defaults
    new Context(tracerProvider: $tracerProvider),
);
```

Registering again replaces the tracer provider and settings; it never records an operation twice.

### Options

| Option | Environment variable | Default | Description |
|---|---|---|---|
| `rpc_spans` | `OTEL_PHP_INSTRUMENTATION_FIRESTORE_RPC_SPANS` | `span` | `span` emits RPCs as child spans. `event` records them as events on the operation span instead, like the Node.js client, for fewer spans. |
| `record_document_paths` | `OTEL_PHP_INSTRUMENTATION_FIRESTORE_RECORD_DOCUMENT_PATHS` | `false` | Adds `gcp.firestore.document_path` to document operations. Off by default because paths often contain user IDs. |
| `peer_service` | `OTEL_PHP_INSTRUMENTATION_FIRESTORE_PEER_SERVICE` | none | Value for the `peer.service` attribute. |

Disable with `OTEL_PHP_DISABLED_INSTRUMENTATIONS=firestore`.

With the SDK's [configuration file](https://opentelemetry.io/docs/languages/sdk-configuration/declarative-configuration/),
the same options go under `instrumentation/development`:

```yaml
file_format: '1.0'
instrumentation/development:
  php:
    firestore:
      rpc_spans: event
      record_document_paths: false
      peer_service: firestore-main
```

### Adding attributes

`FirestoreAttributes` moves in and out of the context like OpenTelemetry's `Baggage`, and
reads and writes attributes like a PSR-7 `ServerRequestInterface`. It is immutable.

```php
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreAttributes;

// Every Firestore span inside the closure gets app.tenant_id
$user = FirestoreAttributes::getCurrent()
    ->withAttribute('app.tenant_id', $tenant->id)
    ->run(fn () => $db->document("users/$uid")->snapshot());

// Or activate and detach, as with spans and baggage
$scope = FirestoreAttributes::getCurrent()->withAttribute('app.job', 'nightly')->activate();
try {
    // ...
} finally {
    $scope->detach();
}

// Carry attributes elsewhere without changing the current context
$context = FirestoreAttributes::getCurrent()
    ->withAttribute('app.job', 'nightly')
    ->storeInContext(Context::getCurrent());
```

User-supplied attributes take precedence over generated ones.

## What gets traced

| Span | Kind | Methods |
|---|---|---|
| `DocumentReference.Get` / `.Create` / `.Set` / `.Update` / `.Delete` | internal | `DocumentReference::snapshot()`, `create()`, `set()`, `update()`, `delete()` |
| `DocumentReference.ListCollections` | internal | `DocumentReference::collections()`, when iterated |
| `CollectionReference.Add` / `.ListDocuments` | internal | `CollectionReference::add()`, `listDocuments()` (when iterated) |
| `Query.Get` | internal | `Query::documents()`, on queries and collections |
| `AggregationQuery.Get` | internal | `AggregateQuery::getSnapshot()`, and so `Query::count()`, `sum()`, `avg()` |
| `Batch.Commit` | internal | the commit behind each `DocumentReference` write |
| `BulkWriter.Commit` | internal | each batch that `BulkWriter::flush()` or `close()` sends |
| `Transaction.Run` | internal | `FirestoreClient::runTransaction()` |
| `Transaction.Get.Document` / `.Query` / `.Documents` / `.AggregationQuery` | internal | `Transaction::snapshot()`, `runQuery()`, `documents()`, `runAggregateQuery()` |
| `Transaction.Commit` / `.Rollback` | internal | the commit of a transaction, and the rollback after a failure or when it wrote nothing |
| `BatchGetDocuments`, `RunQuery`, `RunAggregationQuery`, `ListDocuments`, `ListCollectionIds`, `BeginTransaction`, `Commit`, `Rollback`, `BatchWrite`, and any other RPC | client | every attempt of every call of the generated `V1\Client\FirestoreClient` |

Which operations get a span, and why, is decided for all languages at once; see
[Supported operations](https://github.com/keitaoouchi/firestore-opentelemetry#supported-operations). The PHP client has no public API
for partition queries, vector queries or pipelines; calling the generated client directly
still produces RPC spans.

Each retry of a transaction adds an `Initiate transaction retry` event to `Transaction.Run`.
gax retries an RPC inside the same operation, and each attempt gets its own RPC span.

### How it hooks in

- Operation spans come from the `opentelemetry` extension's `hook()`, which runs a closure
  before and after a method without changing it. The methods are listed in one table,
  [`Internal/Operations.php`](src/Internal/Operations.php), which the contract tests check
  against the installed google/cloud-firestore.
- RPC spans come from a [gax middleware](https://github.com/googleapis/gax-php), added with
  `prependMiddleware()` to every generated client as it is created. gax places it inside its
  retry middleware, right before the transport, so each attempt gets its own span.

### Lazy results

`listDocuments()` and `collections()` return an `ItemIterator` that fetches pages only when it
is iterated. The instrumentation returns an `ItemIterator` that wraps it: the span starts at the
first read, so it is parented to whatever span is current while you read the results, and it
ends when the results run out, a fetch fails, or the iterator is released. The span is current
only while a page is fetched, so code that runs between reads does not become its child.

## Attributes

| Attribute | Spans | Value |
|---|---|---|
| `db.system.name` | all | `gcp.firestore` |
| `db.operation.name` | all | the span name, e.g. `DocumentReference.Get` or `RunQuery` |
| `db.collection.name` | document, collection and query operations | the collection ID, e.g. `notes` for `users/alice/notes/n1` |
| `gcp.resource.name` | all | `//firestore.googleapis.com/projects/{project}/databases/{database}` |
| `gcp.firestore.settings.project_id` / `.database_id` / `.host` | all | from the client's settings |
| `gcp.firestore.doc_count` | `Query.Get`, `Transaction.Get.Query`, `.Documents`, `.Document` | documents returned |
| `gcp.firestore.response_count` | streaming RPC spans | responses received |
| `gcp.firestore.transaction_type` | `Transaction.Run` | `READ_WRITE` |
| `gcp.firestore.attempts_allowed` | `Transaction.Run` | `maxRetries` + 1 |
| `gcp.firestore.document_path` | document operations | only with `record_document_paths` |
| `peer.service` | all | only with `peer_service` set |
| `error.type` | failed spans | the exception's class |

## Development

```sh
composer update
vendor/bin/phpunit --testsuite unit            # the real library on a fake transport; no grpc needed
vendor/bin/php-cs-fixer check --diff           # coding style (`fix` to apply)
vendor/bin/phpstan analyse                     # static analysis

# integration tests against the Firestore emulator, over gRPC
npx firebase-tools setup:emulators:firestore
java -jar ~/.cache/firebase/emulators/cloud-firestore-emulator-*.jar --host=127.0.0.1 --port=8086 &
FIRESTORE_EMULATOR_HOST=127.0.0.1:8086 vendor/bin/phpunit --testsuite integration
```

Without the `grpc` extension installed, run `composer update --ignore-platform-req=ext-grpc`.

## License

[Apache-2.0](LICENSE)
