# Release History: firestore-opentelemetry

### v0.2.0 / 2026-12-14

* REMOVED: `:rpc_spans` option (RPC spans are always emitted), `BulkWriter.Commit` operation spans
  and cross-thread context propagation (`BulkWriter` emits `BatchWrite` RPC spans only),
  `Initiate transaction retry` span events, and external `Enumerator#next` / derived `Enumerator` /
  GC finalizer wrapping (block-less lazy calls return the upstream `Enumerator` untouched).
* FIXED: Context immutability (frozen attributes and `object_id`-based receiver tracking),
  per-enumeration user-error isolation in streaming RPCs, `AggregateQuery` compatibility with
  google-cloud-firestore 2.13, and IPv6 host normalization.

### v0.1.0 / 2026-12-13

* ADDED: Initial release. Operation spans for the public API of google-cloud-firestore
  2.13 and later, and RPC spans for each gRPC or REST request, with the span names and
  `gcp.firestore.*` attributes of the official Java and Node.js clients.
