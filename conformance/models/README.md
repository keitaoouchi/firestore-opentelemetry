# Span model

The scenarios in `../scenarios/` check the packages on the event orders someone thought to write
down, plus the random ones Hypothesis draws. Interleaved lazy reads (opened, read alongside other
work, exhausted or explicitly closed) are stated here as a TLA+ state machine and checked two ways.

1. **Model checking.** TLC explores every order of events the model allows, within small bounds,
   and checks the invariants from `../invariants.md` in every reachable state.
2. **Trace validation.** Python runs the lazy-read scenarios (fixed and random), and
   `trace_check.py` asks TLC whether some behaviour of the model produces exactly the spans
   recorded, in the order recorded.

## The model

| Model | What it covers | Invariants |
|---|---|---|
| `LazyRead.tla` | Lazy queries (`Query.stream`) read to exhaustion, closed explicitly part-way, or dropped unread, interleaved with application spans and eager document gets | I1, I2, I3, I6 |

`TraceLazyRead.tla` extends the model for trace validation. Every model step a package can be seen
to take (a span starting or ending, the scenario finishing) must match the next recorded event.
Steps nobody can see (opening a query, dropping an unread query) are free. A trace is accepted
when some behaviour consumes all of it.

## Running

Both scripts need Java and `tla2tools.jar` 1.8 (the trace checks use `POSTCONDITION`, which 1.7.4
lacks); set `TLA2TOOLS_JAR` to its path.

```sh
python conformance/models/check_models.py                 # model config, then every mutant
python conformance/models/trace_check.py --lang python --self-test
python conformance/models/trace_check.py --lang python --random 20 --seed 7
```

## How the checks are checked

- `check_models.py` applies each mutant in its `MUTANTS` list (one plausible mistake in one line
  of the model, such as parenting the RPC span to the caller's span or ending the operation before
  its RPC) and requires TLC to report a counter-example.
- `trace_check.py --self-test` breaks accepted traces on purpose (a span never ends, a span ends
  twice, an operation gets another parent) and fails unless every broken trace is rejected.
