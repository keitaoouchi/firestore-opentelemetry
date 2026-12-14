# Conformance tests

One specification, [invariants.md](invariants.md), checked against all three packages by one
checker. Every package runs the same scenarios on its own fake Firestore client, and reports
what it observed in the same JSON shape.

```
scenarios/*.json ──► runners/{python,ruby,php} ──► observation (JSON) ──► check.py ──► I1–I8
```

## Running

```sh
python conformance/check.py --lang python   # needs the python/ package installed
python conformance/check.py --lang ruby     # needs `bundle install` in ruby/
python conformance/check.py --lang php      # needs `composer update` in php/ and ext-opentelemetry
python -m unittest conformance/test_check.py
CONFORMANCE_LANG=ruby python -m pytest conformance/test_random.py   # needs hypothesis and pytest
```

Each scenario runs three times per language: with the instrumentation enabled once (`normal`),
enabled twice (`double`, for I5) and not at all (`uninstrumented`, for I8). `CONFORMANCE_PYTHON`
picks the interpreter for the Python runner; it defaults to the one running the checker.

`test_random.py` has Hypothesis build random scenarios from the same steps (50 per language on a
pull request, 1,000 nightly; `CONFORMANCE_EXAMPLES` sets the number). When one breaks an
invariant, Hypothesis shrinks it to the smallest scenario that still does and prints it as JSON;
save that under `scenarios/` so it keeps being checked. Random scenarios tolerate every invariant
that `known-violations.json` lists for the language, since they cannot tell which listed bug they
hit.

A scenario that uses an API or mode a language does not support (PHP has no lazy queries and no
explicit write batch; Ruby skips external `read`/`close` iteration on lazy `Enumerator`s) is
skipped for that language.

## What a human reviews

- `invariants.md`: what is promised.
- `operations.md`: the span tree each step must produce (I5), and why it differs between languages
  where it does.
- `check.py` and `test_check.py`: how the promise is judged. Every rule has a test showing that it
  catches a broken observation.
- `known-violations.json`: where a package falls short today. The run fails on a violation that
  is not listed, and on a listed violation that no longer occurs, so the list stays accurate.

Runners and scenarios are test code; a mistake there shows up as a failing or skipped scenario.

## Models

[models/](models/README.md) states lazy reads as a TLA+ state machine. TLC checks every order
of events the model allows, and `models/trace_check.py` checks that the spans Python records in
these scenarios are one of those orders.

## Scenario format

A scenario is a list of steps. Steps nest inside `app_span`, which runs them inside a span the
application opens.

| Step | Fields | What the runner does |
|---|---|---|
| `app_span` | `name`, `steps` | Opens a span, runs `steps` inside it |
| `doc.get` / `.create` / `.set` / `.update` / `.delete` | `path` | Calls the document method |
| `col.add` | `path` | Adds a document to the collection |
| `query.get` | `path` | Reads every document of the collection eagerly |
| `query.each` | `path`, `user_span` | Hands each document to user code that opens `user_span`: a block in Ruby, a loop body elsewhere |
| `query.open` / `read` / `close` / `drop` | `path`, `as` / `handle`, `count` / `handle` | Opens a lazy query, reads `count` documents, explicitly closes a started handle, or drops an unread handle |
| `aggregate.get` | `path` | Counts the documents of the collection |
| `batch.commit` | `paths` | Commits one write batch |
| `transaction` | `steps` (`tx.get`, `tx.set`, `tx.fail`) | Runs a read-write transaction; `tx.fail` raises from its body |
| `bulk` | `writes` (`path`, `app_span`) | Enqueues each write, optionally inside a span, then closes the writer |
| `fail_next` | `rpc` | Makes the next call of that RPC fail |

`seed` lists documents that exist before the first step (only the Python fake stores documents).

## Observation format

```json
{
  "spans": [{"id": "…", "name": "Query.Get", "kind": "internal", "foreign": false, "parent": "…",
             "links": [], "status": "unset", "events": [], "attributes": {},
             "start": 4, "end": 9, "end_calls": 1}],
  "steps": [{"id": "0.1", "do": "read", "start": 3, "end": 10, "before": "…", "after": "…",
             "result": ["tokyo"], "exhausted": false, "error": null, "user_code": [{"form": "iteration", "current": "…"}]}],
  "rpcs": ["RunQuery"],
  "rpc_attempts": [{"rpc": "RunQuery", "at": 5, "failed": false}]
}
```

- `start` and `end` come from one counter shared by span starts, span ends and step boundaries, so
  they order events across spans and steps.
- `end_calls` counts calls of the SDK's `end` (`finish` in Ruby), including calls the SDK ignores
  because the span has already ended.
- `foreign` marks spans opened by the scenario rather than by the instrumentation.
- `before` and `after` are the current span when the step starts and ends.
- `rpc_attempts` records each RPC dispatch on the fake transport with its `at` tick and whether
  it failed.
- `read` steps set `exhausted: true` when the iterator reaches the end instead of failing with
  `StopIteration`.
- `bulk` steps add `writes` (for each write, the span current at the time, the document path, and
  `at`, a tick of the shared counter taken just before the write; in PHP also `start` and `end`
  covering the write call) and, in PHP, `batch_thread: "caller"`.
