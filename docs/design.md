# Design notes

Why this gem looks the way it does.

## Public surface

Users touch exactly three things:

1. **Enabling it**: `c.use 'OpenTelemetry::Instrumentation::Firestore'`. Existing Firestore code stays as it is.
2. **Options**: `rpc_spans`, `peer_service` and `record_document_paths`, declared with `OpenTelemetry::Instrumentation::Base.option`. An invalid value logs a warning and falls back to the default, the same as in every contrib gem.
3. **Manual API**: the `attributes` / `context_with_attributes` / `with_attributes` trio.

### Why the manual API has this shape

- Every opentelemetry-ruby-contrib instrumentation that offers a manual API exposes this same trio: Redis, `OpenTelemetry::Helpers::Sql` (mysql2, pg, trilogy) and `OpenTelemetry::Common::HTTP::ClientContext` (nine HTTP clients).
- A block that changes state for its duration and restores it on exit is idiomatic Ruby, as in `I18n.with_locale`. The values live in the OpenTelemetry `Context`, so they don't leak across threads or fibers.
- User-supplied attributes win over generated ones, matching contrib.
- `context_with_attributes` needs explicit braces around its hash. Because it also takes a `parent_context:` keyword, a bare hash would be parsed as keyword arguments. The contrib methods of the same name behave the same way.

### Deliberately left out

| Candidate | Reason |
|---|---|
| `untraced { }` | `OpenTelemetry::Common::Utilities.untraced` already covers every instrumentation. |
| Callable options (hooks) | The contrib author's guide asks instrumentations to avoid `:callable` options that run user code on the critical path. Post-processing belongs in the Collector. |

## Internals

### The Patch DSL (`lib/opentelemetry/instrumentation/firestore/patch.rb`)

Everything that gets instrumented is declared in `patches.rb`:

```ruby
module Query
  extend Patch
  traces :get, :run, as: 'Query.Get', lazy: true, counts: 'gcp.firestore.doc_count'
end
```

- `alias` copies a method body at definition time, so prepending a wrapper for the original name leaves calls through the alias uninstrumented. Listing aliases side by side makes a missed one visible in the declaration itself.
- `lazy: true` is for methods that return `enum_for(...)` when called without a block. Block-less calls pass straight through, and the span starts only when the Enumerator is iterated.
- `traced_methods` returns the declarations, which upstream contract tests can use.

### SpanRecorder

Starts spans, applies common attributes and switches behaviour on `rpc_spans`. There is no equivalent of the enabled/disabled `TraceUtil` pair from the official Java and Node.js clients: an instrumentation that isn't installed prepends nothing, and without a TracerProvider the OpenTelemetry API is already a no-op.

### Why RPC spans come from prepending `Service`

The gRPC client has an official extension point, `interceptors`, but the REST client has none. Wrapping `Service` covers both transports in one place.

## Known issues

- The contrib author's guide asks instrumentations not to add many small methods and objects, both for the instrumented library's performance and for backtrace length. Whether `define_method` plus SpanRecorder is acceptable needs measuring with benchmark-ips. If it isn't, the DSL can generate methods with string `module_eval` instead, as Forwardable does.

## Two layers of tests

- **Unit tests** (`rake test`) run against a fake Firestore (`test/support/fake_firestore.rb`) that reproduces only the real gem's call nesting, aliases, lazy Enumerators and method signatures. They are for exploring the design and for fast regression checks.
- **Integration tests** (`rake test:integration`) run the real google-cloud-firestore against the Firestore emulator. The real gem defines the same constants as the fake, so they run in a separate process.

### What the emulator confirmed (google-cloud-firestore 3.3.0)

- Operation and RPC spans nest exactly as the fake predicted, e.g. `DocumentReference.Set > Batch.Commit > Commit` and `DocumentReference.Get > BatchGetDocuments`.
- Wrapping streaming RPCs in an `Enumerator` works with real gRPC streams. The RPC span still closes when `DocumentReference#get` stops iterating early via `.first`.
- `Service#host` is `nil` unless the user sets it. In that case the span records the GAPIC client's default endpoint, `firestore.googleapis.com:443`.
- `DocumentReference#set(data, merge: nil)` raises `ArgumentError` for `set(name: 'Alice')` without braces, with or without instrumentation, because Ruby 3 separates keyword arguments. The fake originally accepted that call and was fixed to match the real signature. Drift like this is only caught by the integration tests, which is why both layers exist.

## Keeping up with upstream

- Declare the minimum supported version in `compatible`.
- Run the suite against the latest release every night (the `schedule` trigger in `.github/workflows/ci.yml`).
- Contract tests (`test/integration/patch_contract_test.rb`) compare `traced_methods` with the real gem: every wrapped method must still exist upstream, and no new alias of a wrapped method may appear (detected with `UnboundMethod#original_name`). Comparing parameter lists is not implemented yet.
- Still to do: Appraisal for the oldest and newest supported versions, with Renovate bumping the newest.
