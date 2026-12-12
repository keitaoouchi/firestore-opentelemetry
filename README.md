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

Each package follows the conventions of its language's OpenTelemetry contrib repository,
so it lives in its own directory with its own build, tests, and CI workflow.

## License

[Apache-2.0](LICENSE)
