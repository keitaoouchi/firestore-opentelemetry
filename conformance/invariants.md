# Invariants

This document states what every package in this repository guarantees about the spans it
produces, independently of the language. It is the specification that the conformance tests
check, and the part of the repository that humans review. Code changes that keep these
invariants green need no line-by-line review; changes to this file do.

Status: **approved** (2026-12-13). All three packages meet every invariant. Where a package does not meet an invariant yet, the
violation is listed in [known-violations.json](known-violations.json); the conformance tests fail
both on a new violation and on a listed one that has gone away.

## Terms

**Operation span**
: An `INTERNAL` span for one call to a public Firestore API, named as in the
  [Supported operations](../README.md#supported-operations) table (`DocumentReference.Get`,
  `Query.Get`, ...).

**RPC span**
: A `CLIENT` span for one request to the Firestore service, named after the RPC (`Commit`,
  `RunQuery`, ...). Every RPC emits an RPC span.

**Instrumentation span**
: An operation span or an RPC span. Spans created by anything other than this instrumentation
  (the application, other instrumentations) are *foreign spans*.

**Lazy operation**
: An operation whose public call returns an iterator, enumerator or generator without sending a
  request. The request is sent when the caller first iterates it. Examples: Ruby
  `Query#get` without a block, Python `Query.stream()`.

**Instrumented code**
: Code that runs between the moment control enters a traced method (or the first read of a lazy
  operation) and the moment it returns to the caller, including returns by `yield` and by raising.

**User code**
: Code supplied by the application that the instrumented library calls back into: a Ruby block
  passed to a traced method, and the body of a loop that reads a lazy operation.

**Current span**
: The span in the active OpenTelemetry context at a given point of execution.

**End of the scenario**
: The point after the test has closed every started lazy operation, dropped any unread lazy
  results, and closed every `BulkWriter`. Invariants about how a span ends are checked here.

## Invariants

### I1. Every span ends exactly once

Every instrumentation span that was started has had `end` called on it exactly once by the end of
the scenario. A span that never ends and a span whose `end` is called twice both violate I1.

This covers operations that complete normally, operations that raise, lazy operations that are
exhausted or explicitly closed (`close()` / `aclose()`), and unread lazy operations (which start
no span). Abandoning a started lazy iterator without exhausting or closing it is out of scope:
packages do not use GC finalizers to close spans.

### I2. Parents

- The parent of an RPC span is the operation span that sent the request. An RPC sent outside any
  operation span (an API that only gets RPC spans, see the Supported operations table) has the
  current span on the thread sending the request as its parent (none on a background worker thread
  such as `BulkWriter`).
- The parent of an operation span is the current span at the time of the call. For a lazy
  operation it is the current span when iteration starts (`.each` / `.to_a` in Ruby; first
  `__next__` / `__anext__` in Python). External `Fiber` iteration in Ruby (`Enumerator#next`,
  `#peek`) is out of scope.

The parent may be another operation span: `CollectionReference.Add` holds
`DocumentReference.Create`, which holds `Batch.Commit`.

### I3. The context is restored

Whenever control returns from instrumented code to its caller, the current context is the one
that was current when control entered it. This holds for normal returns, for each item handed
out by a lazy operation, and for exceptions.

### I4. User code is not inside an RPC span

The current span while user code runs is never an RPC span.

Whether user code runs inside the operation span depends on how the language hands out results,
and is fixed per language:

| Language | How results reach user code | Current span while user code runs |
|---|---|---|
| Ruby | A block passed to the traced method (or `.each` on its `Enumerator`) | The operation span |
| Python | An iterator, generator or async iterator | The caller's span |
| PHP | Eager return values | The caller's span |

A Ruby block runs inside the method call, so nesting under the operation span matches what the
code says. Python generators yield to the caller's own loop, so the loop body belongs to the
caller.

### I5. The span tree of each operation is fixed

Each call to a public API produces the span tree listed for it in the expected operations table,
[operations.md](operations.md), and nothing else. In particular:

- A public method that delegates to another traced public method on the same object produces one
  operation span, not two (`Transaction#get` for a document calls `Transaction#get_all` in Ruby).
- Enabling the instrumentation twice produces the same spans as enabling it once.

### I6. RPC spans fall within their operation

An RPC span starts no earlier than its parent operation span starts, and ends no later than its
parent ends.

### I7. Errors are recorded once and passed on unchanged

When an exception leaves instrumented code, the innermost instrumentation span it leaves:

- has status `ERROR`,
- has exactly one exception event,
- has `error.type` set to the exception's class name, including its namespace or module
  (`Google::Cloud::NotFoundError`, `google.api_core.exceptions.NotFound`,
  `Google\ApiCore\ApiException`),

and the caller receives the same exception object. Outer spans that the exception also leaves
follow the same rules.

The semantic conventions ask for the "canonical class name" in `error.type`. This specification
reads that as including the module or namespace, so that names from different libraries cannot
collide. Python's built-in exceptions have no module (`ValueError`).

### I8. Observing does not change behaviour

Running the same scenario with and without the instrumentation gives:

- the same return values,
- the same exceptions,
- the same RPCs, in the same order and number.

In particular, calling a lazy operation without reading from it sends no request, with or without
the instrumentation.

## Out of scope

These invariants say nothing about:

- abandoned partial lazy iterators that the caller neither exhausts nor explicitly closes (no GC
  finalizers are used to end spans),
- Ruby external `Fiber` iteration (`Enumerator#next`, `#peek`) or derived `Enumerator` handoff,
- cross-thread context propagation or span links for `BulkWriter` background batches,
- whether the fake Firestore clients used by the conformance tests behave like the real ones
  (the contract tests and the emulator tests cover that),
- performance overhead,
- whether the chosen span names and attributes are useful (that is a design decision, recorded
  in the Supported operations table and each package's README).
