# Span models

The scenarios in `../scenarios/` check the packages on the event orders someone thought to write
down, plus the random ones Hypothesis happens to draw. Two parts of the promise depend on orders
that are hard to write down: where an iterator is dropped, when the garbage collector runs, and
when a worker thread commits. For those two parts, this directory states the promise as a TLA+
state machine and checks it two ways.

1. **Model checking.** TLC explores every order of events the model allows, within small bounds,
   and checks the invariants from `../invariants.md` in every reachable state.
2. **Trace validation.** Each package runs the lazy-read and BulkWriter scenarios (the fixed ones
   and random ones), and `trace_check.py` asks TLC whether some behaviour of the model produces
   exactly the spans the package recorded, in the order it recorded them.

The first shows the design keeps its promise in every order. The second shows each package
follows the design in the orders it was run in.

## The models

| Model | What it covers | Invariants |
|---|---|---|
| `LazyRead.tla` | A lazy query (Ruby `Query#get` without a block, Python `Query.stream`) read to the end, dropped part-way and reclaimed by the garbage collector at any later moment, or never read, interleaved with application spans and an eager document get | I1, I2, I3, I6 as invariants; dropped queries end eventually (a liveness property, under fairness for the collector) |
| `BulkWriter.tla` | Writes enqueued from changing spans, cut into batches of at most `MaxBatch` with no document twice in a batch, committed on up to `Workers` threads at once and in any order (Ruby, Python), or in order by the caller in `close()` (PHP) | I1, I3, I6, I8, and that `close()` returns only after every batch span has ended |

Each `.cfg` file fixes the bounds and the language-specific constants:

| Configuration | Distinct states |
|---|---|
| `LazyRead.cfg` | 38,655 |
| `BulkWriter_background_python.cfg` (a repeated document goes to the next batch) | 4,250,702 |
| `BulkWriter_background_ruby.cfg` (a repeated document raises until the writer flushes) | 51,102 |
| `BulkWriter_caller.cfg` (PHP: commits in `close()`) | 3,540 |

`TraceLazyRead.tla` and `TraceBulkWriter.tla` extend the models for trace validation. Every model
step a package can be seen to take (a span starting or ending, a write, the scenario finishing)
must match the next recorded event. Steps nobody can see (a query changing state inside one call)
are free. A trace is accepted when some behaviour consumes all of it.

## Running

Both scripts need Java and `tla2tools.jar` 1.8 (the trace checks use `POSTCONDITION`, which 1.7.4
lacks); set `TLA2TOOLS_JAR` to its path. Upstream's
[v1.8.0](https://github.com/tlaplus/tlaplus/releases/tag/v1.8.0) is a rolling pre-release, so CI
uses one checked build kept on this repository's `tools/tla2tools-*` release: see
`.github/actions/tla2tools/action.yml` for where it came from and how to update it.

```sh
python conformance/models/check_models.py                 # every configuration, then every mutant
python conformance/models/trace_check.py --lang ruby --self-test
python conformance/models/trace_check.py --lang python --lang php --random 20 --seed 7
```

`trace_check.py` runs the conformance runners, so it needs the same setup as `../check.py`.

## How the checks are checked

A model whose invariants are too weak passes everything, and so does a trace checker that accepts
everything. Both scripts break things on purpose and fail if the break goes unnoticed.

- `check_models.py` applies each mutant in its `MUTANTS` list (one plausible mistake in one line of
  a model, such as parenting the RPC span to the caller's span or letting `close()` return before
  the last commit ends) and requires TLC to report a counter-example. One mutant sets
  `GcEndsSpans = FALSE`, which is how Ruby behaved before the lazy-read fix: dropped queries never
  end their spans, and TLC finds the behaviour that shows it.
- `trace_check.py --self-test` takes every accepted trace and breaks it four ways (a span never
  ends, a span ends twice, an operation gets another parent, a batch loses a link). Every broken
  trace must be rejected.

## Why TLA+

TLC checks every state within the bounds without extra tools, it runs anywhere Java does, and
validating recorded traces against a TLA+ specification is an established technique. Quint, which
reads more like a programming language, would need Apalache for exhaustive checking and has no
trace validation of its own.

## What the models do not say

- The bounds are small (two queries, three writes, batches of two). A bug that needs more is out of
  reach of the model check, although trace validation still sees the real batch size.
- The models describe spans, not results. That a query returns the right documents, or that a
  write reaches Firestore, is for the packages' own tests.
- A batch span can start after its parent has ended: a write inside a request span, then a commit
  on a worker thread after the request finished. This is allowed (I8 asks for a parent or a link,
  not for an open parent), and `ParentStillOpenAtStart` in `BulkWriter.tla` is kept, unchecked, to
  show it: add it to a background configuration and TLC prints how it happens.
- Batches may be committed out of order. Python's default `SendMode.parallel` cuts batches in
  order but hands each to an executor, so two writes to one document, which always land in
  different batches, can reach Firestore in either order. A run with 50 random scenarios recorded
  this; the model allowed only in-order commits until then.
- Trace validation checks the fake clients the runners use. It found one place where a fake
  differed from the real client: the Ruby fake put two writes to one document in a batch, which
  google-cloud-firestore refuses until the writer flushes. The fake now matches the real gem.
