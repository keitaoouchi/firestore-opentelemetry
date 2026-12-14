"""Runs a conformance scenario against the Python package and prints what it observed.

    python conformance/runners/python/runner.py normal < scenario.json

The observation format is described in conformance/README.md.
"""

from __future__ import annotations

import json
import sys
import threading
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path
from typing import Any

PYTHON_DIR = Path(__file__).resolve().parents[3] / "python"
sys.path.insert(0, str(PYTHON_DIR))

from google.api_core import exceptions  # noqa: E402
from google.cloud import firestore  # noqa: E402
from opentelemetry import trace  # noqa: E402
from opentelemetry.sdk.trace import ReadableSpan, Span, SpanProcessor, TracerProvider  # noqa: E402
from opentelemetry.trace import StatusCode  # noqa: E402

from opentelemetry.instrumentation.firestore import FirestoreInstrumentor  # noqa: E402
from tests.fake_firestore import FakeFirestore  # noqa: E402

APP_SCOPE = "conformance"
VALID_MODES = ("normal", "uninstrumented", "double")


class Unsupported(Exception):
    """The scenario uses an API this package does not have."""


class Clock:
    """One counter orders span starts, span ends and step boundaries."""

    def __init__(self) -> None:
        self.now = 0
        self._lock = threading.Lock()

    def tick(self) -> int:
        with self._lock:
            self.now += 1
            return self.now


class Recorder(SpanProcessor):
    def __init__(self, clock: Clock) -> None:
        self.clock = clock
        self._lock = threading.Lock()
        self.started: dict[int, tuple[int, Span]] = {}
        self.ended: dict[int, tuple[int, ReadableSpan]] = {}
        self.end_calls: dict[int, int] = {}

    def on_start(self, span: Span, parent_context: Any = None) -> None:
        with self._lock:
            self.started[span.context.span_id] = (self.clock.tick(), span)

    def on_end(self, span: ReadableSpan) -> None:
        with self._lock:
            self.ended[span.context.span_id] = (self.clock.tick(), span)

    def count_ends(self) -> None:
        """Counts every call of Span.end, including those the SDK ignores."""
        original = Span.end
        calls = self.end_calls
        lock = self._lock

        def end(span: Span, end_time: int | None = None) -> None:
            with lock:
                calls[span.context.span_id] = calls.get(span.context.span_id, 0) + 1
            original(span, end_time)

        Span.end = end  # type: ignore[method-assign]

    def spans(self) -> list[dict[str, Any]]:
        with self._lock:
            started_items = list(self.started.items())
            ended = dict(self.ended)
            end_calls = dict(self.end_calls)
        out = []
        for span_id, (start, live) in started_items:
            end, done = ended.get(span_id, (None, live))
            out.append(
                {
                    "id": _hex(span_id),
                    "name": done.name,
                    "kind": done.kind.name.lower(),
                    "foreign": done.instrumentation_scope is not None and done.instrumentation_scope.name == APP_SCOPE,
                    "parent": _hex(done.parent.span_id) if done.parent else None,
                    "links": [_hex(link.context.span_id) for link in done.links],
                    "status": {StatusCode.ERROR: "error", StatusCode.OK: "ok"}.get(done.status.status_code, "unset"),
                    "events": [{"name": e.name, "attributes": _json(dict(e.attributes or {}))} for e in done.events],
                    "attributes": _json(dict(done.attributes or {})),
                    "start": start,
                    "end": end,
                    "end_calls": end_calls.get(span_id, 0),
                }
            )
        return out


def _hex(span_id: int) -> str:
    return format(span_id, "016x")


def _json(value: Any) -> Any:
    if isinstance(value, dict):
        return {k: _json(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [_json(v) for v in value]
    if isinstance(value, (str, int, float, bool)) or value is None:
        return value
    return str(value)


def _current() -> str | None:
    context = trace.get_current_span().get_span_context()
    return _hex(context.span_id) if context.is_valid else None


def _error_type(exc: BaseException) -> str:
    """The class name with its module, as invariants.md asks for; built-in classes have none."""
    module = type(exc).__module__
    return type(exc).__qualname__ if module == "builtins" else f"{module}.{type(exc).__qualname__}"


class Runner:
    def __init__(self, scenario: dict[str, Any], mode: str) -> None:
        if mode not in VALID_MODES:
            raise ValueError(f"unknown mode: {mode!r}")
        self.scenario = scenario
        self.clock = Clock()
        self.recorder = Recorder(self.clock)
        self.recorder.count_ends()
        provider = TracerProvider()
        provider.add_span_processor(self.recorder)
        self.tracer = provider.get_tracer(APP_SCOPE)
        if mode != "uninstrumented":
            FirestoreInstrumentor().instrument(tracer_provider=provider)
        if mode == "double":
            FirestoreInstrumentor().instrument(tracer_provider=provider)
        self.fake = FakeFirestore()
        self._rpc_lock = threading.Lock()
        self.rpc_attempts: list[dict[str, Any]] = []
        self.fake.on_rpc = self._record_rpc
        for path in scenario.get("seed", []):
            self.fake.seed(path, {"n": 1})
        self.db = self.fake.client
        self.handles: dict[str, Iterator[Any]] = {}
        self.steps: list[dict[str, Any]] = []

    def _record_rpc(self, rpc: str, failed: bool) -> None:
        with self._rpc_lock:
            self.rpc_attempts.append({"rpc": rpc, "at": self.clock.tick(), "failed": failed})

    @contextmanager
    def app_span(self, name: str | None) -> Iterator[None]:
        if name is None:
            yield
            return
        with self.tracer.start_as_current_span(name):
            yield

    def run(self) -> dict[str, Any]:
        try:
            self.run_steps(self.scenario["steps"], "")
        except Unsupported as exc:
            return {"unsupported": True, "reason": str(exc)}
        self.handles.clear()
        with self._rpc_lock:
            rpc_attempts = list(self.rpc_attempts)
        return {
            "language": "python",
            "spans": self.recorder.spans(),
            "steps": self.steps,
            "rpcs": list(self.fake.calls),
            "rpc_attempts": rpc_attempts,
        }

    def run_steps(self, steps: list[dict[str, Any]], prefix: str) -> None:
        for index, step in enumerate(steps):
            self.run_step(step, f"{prefix}{index}")

    def run_step(self, step: dict[str, Any], step_id: str) -> None:
        record: dict[str, Any] = {"id": step_id, "do": step["do"], "error": None, "result": None}
        self.steps.append(record)
        record["start"] = self.clock.tick()
        record["before"] = _current()
        try:
            record["result"] = self.perform(step, step_id, record)
        except Unsupported:
            raise
        except Exception as exc:  # noqa: BLE001 - every error is part of the observation
            record["error"] = {"type": _error_type(exc)}
        record["after"] = _current()
        record["end"] = self.clock.tick()

    def perform(self, step: dict[str, Any], step_id: str, record: dict[str, Any]) -> Any:
        do = step["do"]
        db = self.db
        if do == "app_span":
            with self.app_span(step["name"]):
                self.run_steps(step["steps"], f"{step_id}.")
            return None
        if do == "fail_next":
            self.fake.fail_next[step["rpc"]] = exceptions.ServiceUnavailable("injected by the scenario")
            return None
        if do == "doc.get":
            return {"exists": db.document(step["path"]).get().exists}
        if do in ("doc.create", "doc.set", "doc.update"):
            getattr(db.document(step["path"]), do.split(".")[1])({"n": 1})
            return None
        if do == "doc.delete":
            db.document(step["path"]).delete()
            return None
        if do == "col.add":
            # A fixed ID, so that later reads return the same results with and without the instrumentation.
            db.collection(step["path"]).add({"n": 1}, document_id="added")
            return None
        if do == "query.get":
            return [d.id for d in db.collection(step["path"]).get()]
        if do == "query.each":
            ids = []
            for doc in db.collection(step["path"]).stream():
                record.setdefault("user_code", []).append({"form": "iteration", "current": _current()})
                with self.app_span(step.get("user_span")):
                    ids.append(doc.id)
            return ids
        if do == "query.open":
            self.handles[step["as"]] = db.collection(step["path"]).stream()
            return None
        if do == "read":
            handle = self.handles[step["handle"]]
            docs = []
            for _ in range(step["count"]):
                try:
                    docs.append(next(handle).id)
                except StopIteration:
                    record["exhausted"] = True
                    break
            return docs
        if do == "close":
            handle = self.handles.pop(step["handle"])
            close = getattr(handle, "close", None)
            if callable(close):
                close()
            return None
        if do == "drop":
            del self.handles[step["handle"]]
            return None
        if do == "aggregate.get":
            return [[r.value for r in results] for results in db.collection(step["path"]).count().get()]
        if do == "batch.commit":
            batch = db.batch()
            for path in step["paths"]:
                batch.set(db.document(path), {"n": 1})
            batch.commit()
            return None
        if do == "transaction":
            return self.transaction(step["steps"])
        if do == "bulk":
            self.bulk(step["writes"], record)
            return None
        raise Unsupported(do)

    def transaction(self, steps: list[dict[str, Any]]) -> Any:
        db = self.db

        @firestore.transactional
        def body(tx: Any) -> list[Any]:
            results = []
            for step in steps:
                if step["do"] == "tx.get":
                    results.append([d.exists for d in tx.get(db.document(step["path"]))])
                elif step["do"] == "tx.set":
                    tx.set(db.document(step["path"]), {"n": 1})
                elif step["do"] == "tx.fail":
                    raise ValueError("raised by the scenario")
                else:
                    raise Unsupported(step["do"])
            return results

        return body(db.transaction())

    def bulk(self, writes: list[dict[str, Any]], record: dict[str, Any]) -> None:
        writer = self.db.bulk_writer()
        observed: list[dict[str, Any]] = []
        record["writes"] = observed
        try:
            for write in writes:
                with self.app_span(write.get("app_span")):
                    observed.append({"current": _current(), "path": write["path"], "at": self.clock.tick()})
                    writer.set(self.db.document(write["path"]), {"n": 1})
        finally:
            writer.close()


def main() -> None:
    mode = sys.argv[1] if len(sys.argv) > 1 else "normal"
    scenario = json.load(sys.stdin)
    json.dump(Runner(scenario, mode).run(), sys.stdout)


if __name__ == "__main__":
    main()
