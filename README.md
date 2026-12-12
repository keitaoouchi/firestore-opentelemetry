# firestore-opentelemetry

OpenTelemetry instrumentation for the Google Cloud Firestore client libraries.

Each package emits the same two layers of spans, with the span names and `gcp.firestore.*`
attributes used by the official Java and Node.js clients:

```
DocumentReference.Set          (internal)  operation span: one per public API call
└─ Batch.Commit                (internal)
   └─ Commit                   (client)    RPC span: one per request
```

| Language | Directory | Package | Status |
|---|---|---|---|
| Ruby | [`ruby/`](ruby) | `firestore-opentelemetry` (RubyGems) | Early development |
| Python | [`python/`](python) | `firestore-opentelemetry` (PyPI) | Early development |
| PHP | [`php/`](php) | `keitaoouchi/firestore-opentelemetry` (Packagist) | Early development |

Each package follows the conventions of its language's OpenTelemetry contrib repository,
so it lives in its own directory with its own build, tests, and CI workflow.

## Supported operations

An operation gets an operation span only when both the Java and the Node.js clients trace it,
under the name they share. Every span then has a counterpart in both official clients, so one
dashboard or alert covers services written in any of these languages. Every RPC still gets an
RPC span, whether or not its operation gets one.

| Operation span | Ruby | Python | PHP |
|---|---|---|---|
| `DocumentReference.Get` / `.Create` / `.Set` / `.Update` / `.Delete` | ✓ | ✓ | ✓ |
| `DocumentReference.ListCollections` | ✓ | ✓ | ✓ |
| `CollectionReference.Add` / `.ListDocuments` | ✓ | ✓ | ✓ |
| `Query.Get` | ✓ | ✓ | ✓ |
| `AggregationQuery.Get` | ✓ | ✓ | ✓ |
| `PartitionQuery` | ✓ | ✓ | no such API |
| `Batch.Commit` | ✓ | ✓ | ✓ |
| `BulkWriter.Commit` | ✓ | ✓ | ✓ |
| `Transaction.Run` | ✓ | ✓ | ✓ |
| `Transaction.Get.Document` / `.Query` / `.Documents` / `.AggregationQuery` | ✓ | ✓ | ✓ |
| `Transaction.Commit` / `.Rollback` | ✓ | ✓ | ✓ |

These get RPC spans only:

| Operation | Why | Ruby | Python | PHP |
|---|---|---|---|---|
| Vector queries (`find_nearest`) | Neither client names them | no such API | `RunQuery` | no such API |
| Pipelines | Only the Java client names them (`Pipeline.Execute`) | no such API | `ExecutePipeline` | no such API |

Each package's README maps these spans to its own methods.

## License

[Apache-2.0](LICENSE)
