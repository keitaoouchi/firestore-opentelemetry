# Changelog

All notable changes to this package are documented in this file.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this package adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-12-13

### Added

- Initial release. Auto-instrumentation for google/cloud-firestore 2.x through the
  `opentelemetry` extension: operation spans for the public API and RPC spans for each
  request attempt, with the span names and `gcp.firestore.*` attributes of the official
  Java and Node.js clients.

[0.1.0]: https://github.com/keitaoouchi/firestore-opentelemetry/releases/tag/php/v0.1.0
