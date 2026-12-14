# firestore-opentelemetry

OpenTelemetry instrumentation for the Google Cloud Firestore client libraries.

Each package emits the same two layers of spans, with the span names and `gcp.firestore.*`
attributes used by the official Java and Node.js clients:

```
DocumentReference.Set          (internal)  operation span: one per public API call
└─ Batch.Commit                (internal)
   └─ Commit                   (client)    RPC span: one per request
```

Here is one request of the [example checkout service](examples) in Grafana Tempo: a query, a
transaction that Firestore aborts and the client retries, an aggregation query, and a write
batch (`BulkWriter` emits independent `BatchWrite` RPC spans from its worker threads).
`docker compose up` in [`examples/`](examples) reproduces it with the Firestore emulator.

![A checkout trace in Grafana Tempo](examples/screenshots/checkout-trace.png)

| Language | Directory | Mirror | Package | Status |
|---|---|---|---|---|
| Ruby | [`ruby/`](ruby) | [firestore-opentelemetry-ruby](https://github.com/keitaoouchi/firestore-opentelemetry-ruby) | `firestore-opentelemetry` (RubyGems) | Early development |
| Python | [`python/`](python) | [firestore-opentelemetry-python](https://github.com/keitaoouchi/firestore-opentelemetry-python) | `firestore-opentelemetry` (PyPI) | Early development |
| PHP | [`php/`](php) | [firestore-opentelemetry-php](https://github.com/keitaoouchi/firestore-opentelemetry-php) | `keitaoouchi/firestore-opentelemetry` (Packagist) | Early development |

Each package follows the conventions of its language's OpenTelemetry contrib repository,
so it lives in its own directory with its own build, tests, and CI workflow.

## Repository layout

All development happens here, so that one pull request can change the span specification in
[`conformance/`](conformance) and every package that implements it. Users of one language,
though, should not have to wade through the other two. So each package directory is also
mirrored to a repository of its own, with the package at its root:

- On every push to `main`, the [Split](.github/workflows/split.yml) workflow runs
  `git subtree split` on each directory and pushes the result to the mirror's `main`.
  The split is deterministic, so each push fast-forwards the mirror.
- A tag named `<directory>/v<version>`, such as `php/v0.1.0`, is pushed to that package's
  mirror as `v<version>`. Packagist reads versions from these tags, since it can only
  publish a package whose `composer.json` is at the root of a repository.
- The mirrors are read-only. Please open issues and pull requests here; a pull request
  opened against a mirror is closed with a pointer to this repository.

## Releasing

Each package is released on its own, by pushing a tag `<directory>/v<version>` on a commit
of `main`:

1. In a pull request, set the package's version (Ruby and Python; PHP takes it from the tag)
   and add a section for it to the package's `CHANGELOG.md`.
2. After the pull request is merged, tag the merge commit, such as
   `git tag python/v0.2.0 <commit> && git push origin python/v0.2.0`.

The [Release](.github/workflows/release.yml) workflow checks that the tag is on `main` and
matches the package's version, publishes the Ruby gem to RubyGems.org or the Python package
to PyPI through trusted publishing (no stored API tokens), mirrors the tag (`v<version>`) to
that package's mirror repository (from which Packagist picks up PHP releases), and creates a
GitHub Release with the changelog section.

## CI

[CI](.github/workflows/ci.yml) is the one workflow that runs on pushes and pull requests. It
finds the package directories a change touches and calls only their workflows
([Ruby](.github/workflows/ruby.yml), [Python](.github/workflows/python.yml),
[PHP](.github/workflows/php.yml)), plus the [conformance](.github/workflows/conformance.yml)
scenarios for those packages. Its last job, **All checks passed**, succeeds when every called
workflow passed or had nothing to check, so it is the only check a branch rule needs to require.

- Unit tests run on every supported runtime against the oldest and the newest supported client.
  Integration tests against the Firestore emulator run on the oldest and the newest runtime.
- Every night, CI runs all three packages against their newest dependencies, to catch an
  upstream release that breaks the instrumentation before a user does.
- The emulator is downloaded once per pinned firebase-tools release and then cached
  ([action](.github/actions/firestore-emulator/action.yml)).

## Supported operations

An operation gets an operation span only when both the Java and the Node.js clients trace it,
under the name they share. Every span then has a counterpart in both official clients, so one
dashboard or alert covers services written in any of these languages. Every RPC still gets an
RPC span, whether or not its operation gets one.

| Operation span | Ruby | Python | PHP |
|---|---|---|---|
| `DocumentReference.Get` / `.Create` / `.Set` / `.Update` / `.Delete` | ✓ | ✓ | ✓ |
| `DocumentReference.ListCollections` | ✓ | ✓ | RPC span only (`ListCollectionIds`) |
| `CollectionReference.Add` | ✓ | ✓ | ✓ |
| `CollectionReference.ListDocuments` | ✓ | ✓ | RPC span only (`ListDocuments`) |
| `Query.Get` | ✓ | ✓ | ✓ |
| `AggregationQuery.Get` | ✓ | ✓ | ✓ |
| `PartitionQuery` | ✓ | ✓ | no such API |
| `Batch.Commit` | ✓ | ✓ | ✓ |
| `Transaction.Run` | ✓ | ✓ | ✓ |
| `Transaction.Get.Document` / `.Query` / `.Documents` / `.AggregationQuery` | ✓ | ✓ | ✓ |
| `Transaction.Commit` / `.Rollback` | ✓ | ✓ | ✓ |

These get RPC spans only:

| Operation | Why | Ruby | Python | PHP |
|---|---|---|---|---|
| `BulkWriter` | Avoids monkey-patching private batch internals and cross-thread context injection | `BatchWrite` | `BatchWrite` | `BatchWrite` |
| PHP lazy `collections()` / `listDocuments()` | Avoids wrapping `ItemIterator` without calling its parent constructor | — | — | `ListCollectionIds` / `ListDocuments` |
| Vector queries (`find_nearest`) | Neither client names them | no such API | `RunQuery` | no such API |
| Pipelines | Only the Java client names them (`Pipeline.Execute`) | no such API | `ExecutePipeline` | no such API |

Each package's README maps these spans to its own methods.

## License

[Apache-2.0](LICENSE)
