# Changelog

All notable changes to this package are documented in this file.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this package adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.2.0] - 2026-12-14

### Removed

- `rpc_spans` option (`OTEL_PHP_INSTRUMENTATION_FIRESTORE_RPC_SPANS`, `RpcSpans`); RPC spans are
  always emitted.
- `FirestoreComponentProvider` (YAML declarative configuration SPI).
- `BulkWriter.Commit` operation spans, `Initiate transaction retry` span events, and lazy
  `ItemIterator` wrappers for `DocumentReference::collections()` and
  `CollectionReference::listDocuments()`. Those APIs now emit RPC spans only (`BatchWrite`,
  `ListCollectionIds`, `ListDocuments`).

### Fixed

- Fiber-safe active span tracking, `NoopHookManager` handling, pre-existing `GapicClient` call
  stack hooking, `Transaction::snapshot` attributes and `doc_count`, and pre-hook exception cleanup
  in `Hooks`.
- `TracedServerStream` parent construction and `__clone()`, `RpcTracker` destructor cleanup for
  cancelled promises, `GapicClient::__construct` exception handling, and IPv6 host normalization.
- Declared direct dependencies (including `ext-opentelemetry`) in `composer.json`.

## [0.1.0] - 2026-12-13

### Added

- Initial release. Auto-instrumentation for google/cloud-firestore 2.x through the
  `opentelemetry` extension: operation spans for the public API and RPC spans for each
  request attempt, with the span names and `gcp.firestore.*` attributes of the official
  Java and Node.js clients.

[0.2.0]: https://github.com/keitaoouchi/firestore-opentelemetry/compare/php/v0.1.0...php/v0.2.0
[0.1.0]: https://github.com/keitaoouchi/firestore-opentelemetry/releases/tag/php/v0.1.0
