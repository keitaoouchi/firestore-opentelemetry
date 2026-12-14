# Examples

A checkout service that runs against the Firestore emulator and sends its traces to
[grafana/otel-lgtm](https://github.com/grafana/docker-otel-lgtm), a single container with an
OpenTelemetry Collector, Tempo, Loki, Prometheus, and Grafana for local development.

```sh
cd examples
docker compose up --build
```

Compose starts three containers:

| Service | What it is |
|---|---|
| `lgtm` | Grafana on [localhost:3000](http://localhost:3000), and OTLP on 4317 (gRPC) and 4318 (HTTP) |
| `firestore` | The Cloud Firestore emulator on 8086, built from [`firestore-emulator/`](firestore-emulator) with the firebase-tools release CI uses |
| `checkout-ruby` | [`ruby/checkout.rb`](ruby/checkout.rb), using the gem in [`../ruby`](../ruby). It places three orders and exits. |

Then open **Explore → Tempo** in Grafana (no login needed), search for `POST /checkout`,
and open the slowest trace. To place more orders, run `docker compose run --rm checkout-ruby`.

## What the trace shows

One request touches most of what the instrumentation traces: a lazily iterated query, a
read-write transaction, BulkWriter batches sent from worker threads, an aggregation query, and a
write batch. Each operation span has its RPC span under it; the RPC spans carry
`peer.service=firestore`, so Tempo draws them as a separate `firestore` service.

![The POST /checkout trace in Grafana Tempo](screenshots/checkout-trace.png)

Things to look for:

- **The transaction is retried.** For the first order, a concurrent `POST /admin/restock` request
  holds the same product, so Firestore aborts the checkout's first commit with `ABORTED`. The
  failed `Transaction.Commit` and its `Commit` RPC record the error, followed by a second round
  of reads and a commit under `Transaction.Run`. Since the retry succeeded, `Transaction.Run`
  itself is not an error.
- **BulkWriter emits RPC spans.** BulkWriter sends its `BatchWrite` RPCs from background worker
  threads, so each batch appears as a `BatchWrite` client span without cross-thread context
  injection.
- **The query span covers iteration.** `Query.Get` starts when the results are first iterated,
  because that is when google-cloud-firestore sends `RunQuery`.

![The aborted Transaction.Commit span, with its AbortedError](screenshots/transaction-retry.png)

The emulator aborts the commit after a lock timeout of about two seconds, which is why the first
order's trace is so much longer than the others. Real Firestore resolves the conflict sooner.

## Running outside Compose

The app reads the standard environment variables, so it can run on the host against the
same containers:

```sh
docker compose up -d lgtm firestore
cd ruby
bundle install
FIRESTORE_EMULATOR_HOST=127.0.0.1:8086 OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318 \
  bundle exec ruby checkout.rb
```

`checkout.rb` adds an `Authorization: Bearer owner` header only when `FIRESTORE_EMULATOR_HOST`
is set, because the emulator accepts `BatchWrite`, which BulkWriter sends, only from an owner.
