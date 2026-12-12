"""Trace validation: are the traces the packages record behaviours the models allow?

Runs scenarios through the conformance runners (see ../README.md), turns each
observation into a sequence of events, and asks TLC whether some behaviour of
the matching model (LazyRead.tla or BulkWriter.tla) produces exactly those
events. check_models.py checks the models on their own (see README.md); this
script checks the packages against them.

Usage:
    python conformance/models/trace_check.py --lang python [--lang ruby ...] [--random N]
    python conformance/models/trace_check.py --lang ruby --self-test

TLC comes from tla2tools.jar: set TLA2TOOLS_JAR to its path.

--self-test breaks accepted traces on purpose (drops an end, moves a parent,
ends a span twice, loses a link) and fails unless every broken trace is
rejected, so that an accepting model is known to be able to say no.
"""

from __future__ import annotations

import argparse
import copy
import json
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

from check import observe  # noqa: E402

SEED = ["cities/tokyo", "cities/osaka", "cities/kyoto"]
LAZY_STEPS = {"app_span", "query.open", "read", "drop", "doc.get"}
BULK_STEPS = {"app_span", "bulk"}
LANGS_WITH_LAZY_QUERIES = {"python", "ruby"}


class OutOfScope(Exception):
    """The observation holds something the model does not describe."""


@dataclass
class Trace:
    model: str
    events: list[dict[str, Any]]
    constants: dict[str, Any]


# --- From observations to traces -----------------------------------------------------------


def _event(kind: str, **fields: Any) -> dict[str, Any]:
    """Every event has every field, so that TLC can compare any of them."""
    return {"kind": kind, "name": "", "parent": 0, "span": 0, "links": frozenset(), "doc": "", **fields}


def _span_events(obs: dict[str, Any], names: set[str]) -> tuple[list[tuple[int, dict[str, Any]]], dict[str, int]]:
    """Start and end events, with span ids renumbered 1, 2, ... in start order."""
    spans = sorted(obs["spans"], key=lambda s: s["start"])
    ids = {s["id"]: n for n, s in enumerate(spans, start=1)}
    timed = []
    for span in spans:
        name = "app" if span["foreign"] else span["name"]
        if name not in names:
            raise OutOfScope(f"span {span['name']!r}")
        parent = ids.get(span["parent"], 0) if span["parent"] else 0
        links = frozenset(ids[link] for link in span["links"])
        timed.append((span["start"], _event("start", name=name, parent=parent, links=links)))
        ended_at = span["end"] if span["end"] is not None else span["start"]
        for _ in range(span["end_calls"]):
            timed.append((ended_at, _event("end", span=ids[span["id"]])))
    return timed, ids


def lazy_trace(obs: dict[str, Any]) -> Trace:
    names = {"app", "Query.Get", "RunQuery", "DocumentReference.Get", "BatchGetDocuments"}
    timed, _ = _span_events(obs, names)
    events = [e for _, e in sorted(timed, key=lambda t: t[0])] + [_event("finish")]
    queries = sum(1 for s in obs["steps"] if s["do"] == "query.open")
    return Trace(
        "LazyRead",
        events,
        {
            "Queries": frozenset(range(1, max(queries, 1) + 1)),
            "MaxApp": sum(1 for e in events if e["name"] == "app"),
            "MaxOther": sum(1 for e in events if e["name"] == "DocumentReference.Get"),
            "GcEndsSpans": True,
        },
    )


def bulk_trace(obs: dict[str, Any], lang: str) -> Trace:
    names = {"app", "BulkWriter.Commit", "BatchWrite"}
    timed, ids = _span_events(obs, names)
    writes = [w for step in obs["steps"] if step["do"] == "bulk" for w in step.get("writes", [])]
    for write in writes:
        parent = ids[write["current"]] if write["current"] else 0
        timed.append((write["at"], _event("write", doc=write["path"], parent=parent)))
    caller = any(step.get("batch_thread") == "caller" for step in obs["steps"])
    events = [e for _, e in sorted(timed, key=lambda t: t[0])] + [_event("finish")]
    return Trace(
        "BulkWriter",
        events,
        {
            "Docs": frozenset(w["path"] for w in writes) or frozenset({"none"}),
            "MaxWrites": len(writes),
            "MaxBatch": 20,
            "MaxApp": sum(1 for e in events if e["name"] == "app"),
            "Workers": 2,
            "Mode": "caller" if caller else "background",
            # Ruby and PHP refuse a second write to a document; Python puts it in the next batch.
            "RejectRepeats": lang != "python",
        },
    )


# --- Running TLC ---------------------------------------------------------------------------


def tla(value: Any) -> str:
    if isinstance(value, bool):
        return "TRUE" if value else "FALSE"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, str):
        return json.dumps(value)
    if isinstance(value, (set, frozenset)):
        return "{" + ", ".join(sorted(tla(v) for v in value)) + "}"
    if isinstance(value, list):
        return "<<" + ", ".join(tla(v) for v in value) + ">>"
    if isinstance(value, dict):
        return "[" + ", ".join(f"{k} |-> {tla(v)}" for k, v in value.items()) + "]"
    raise TypeError(value)


@dataclass
class Verdict:
    accepted: bool
    matched: int
    total: int
    output: str


def run_tlc(trace: Trace) -> Verdict:
    jar = os.environ.get("TLA2TOOLS_JAR")
    if not jar:
        sys.exit("Set TLA2TOOLS_JAR to the path of tla2tools.jar.")
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        for name in (trace.model, f"Trace{trace.model}"):
            shutil.copy(HERE / f"{name}.tla", work)
        (work / "TraceData.tla").write_text(
            "---- MODULE TraceData ----\nEXTENDS Sequences\nTrace == " + tla(trace.events) + "\n====\n"
        )
        constants = "\n".join(f"    {k} = {tla(v)}" for k, v in trace.constants.items())
        (work / "trace.cfg").write_text(
            f"SPECIFICATION TraceSpec\nCONSTANTS\n{constants}\n"
            "INVARIANTS\n    LongestPrefix\n    NotAccepted\nPOSTCONDITION Report\n"
        )
        proc = subprocess.run(
            [
                "java",
                "-XX:+UseParallelGC",
                "-cp",
                jar,
                "tlc2.TLC",
                "-workers",
                "1",
                "-deadlock",
                "-config",
                "trace.cfg",
                f"Trace{trace.model}.tla",
            ],
            cwd=work,
            capture_output=True,
            text=True,
            check=False,
        )
    out = proc.stdout + proc.stderr
    if "Invariant NotAccepted is violated" in out:
        return Verdict(True, len(trace.events), len(trace.events), out)
    found = re.search(r'<<"matched", (\d+), "of", (\d+)>>', out)
    if not found:
        raise RuntimeError(f"TLC failed:\n{out}")
    return Verdict(False, int(found[1]), int(found[2]), out)


# --- Scenarios -----------------------------------------------------------------------------


def random_lazy_scenario(rng: random.Random) -> dict[str, Any]:
    handles = 0

    def steps(depth: int) -> list[dict[str, Any]]:
        nonlocal handles
        out: list[dict[str, Any]] = []
        for _ in range(rng.randint(1, 3)):
            kind = rng.choice(["get", "lazy", "lazy", "span"] if depth < 2 else ["get", "lazy"])
            if kind == "span":
                out.append({"do": "app_span", "name": f"span{depth}", "steps": steps(depth + 1)})
            elif kind == "get":
                out.append({"do": "doc.get", "path": rng.choice(SEED)})
            else:
                handle = f"q{handles}"
                handles += 1
                out.append({"do": "query.open", "path": "cities", "as": handle})
                for _ in range(rng.randint(0, 4)):
                    out.append({"do": "read", "handle": handle, "count": 1})
                if rng.random() < 0.5:
                    out.append({"do": "drop", "handle": handle})
        return out

    return {"seed": SEED, "steps": steps(0)}


def random_bulk_scenario(rng: random.Random) -> dict[str, Any]:
    writes = []
    for _ in range(rng.randint(1, 5)):
        write: dict[str, Any] = {"path": rng.choice(["cities/a", "cities/b", "cities/c"])}
        if rng.random() < 0.6:
            write["app_span"] = rng.choice(["first", "second", "third"])
        writes.append(write)
    step = {"do": "bulk", "writes": writes}
    if rng.random() < 0.5:
        step = {"do": "app_span", "name": "request", "steps": [step]}
    return {"seed": SEED, "steps": [step]}


def uses_only(scenario: dict[str, Any], allowed: set[str]) -> bool:
    def walk(steps: list[dict[str, Any]]) -> bool:
        return all(s["do"] in allowed and walk(s.get("steps", [])) for s in steps)

    return walk(scenario["steps"])


def scenarios(lang: str, count: int, seed: int) -> list[tuple[str, str, dict[str, Any]]]:
    """(name, model, scenario) for the fixed scenarios in scope and `count` random ones per model."""
    found = []
    for file in sorted((HERE.parent / "scenarios").glob("*.json")):
        scenario = json.loads(file.read_text())
        if lang in LANGS_WITH_LAZY_QUERIES and uses_only(scenario, LAZY_STEPS):
            found.append((file.stem, "LazyRead", scenario))
        elif uses_only(scenario, BULK_STEPS):
            found.append((file.stem, "BulkWriter", scenario))
    rng = random.Random(seed)
    for n in range(count):
        if lang in LANGS_WITH_LAZY_QUERIES:
            found.append((f"random-lazy-{n}", "LazyRead", random_lazy_scenario(rng)))
        found.append((f"random-bulk-{n}", "BulkWriter", random_bulk_scenario(rng)))
    return found


def trace_of(model: str, obs: dict[str, Any], lang: str) -> Trace:
    return lazy_trace(obs) if model == "LazyRead" else bulk_trace(obs, lang)


# --- Breaking traces on purpose ------------------------------------------------------------


def broken_versions(trace: Trace) -> list[tuple[str, Trace]]:
    """Traces that differ from an accepted one in a way the model must not allow."""
    out = []
    events = trace.events
    instrumented = [i for i, e in enumerate(events) if e["kind"] == "start" and e["name"] != "app"]
    ends = [i for i, e in enumerate(events) if e["kind"] == "end"]

    def variant(label: str, change: Any) -> None:
        broken = copy.deepcopy(trace)
        change(broken.events)
        out.append((label, broken))

    if ends:
        variant("a span never ends", lambda ev: ev.pop(ends[-1]))
        variant("a span ends twice", lambda ev: ev.insert(ends[0] + 1, dict(ev[ends[0]])))
    if instrumented:
        first = instrumented[0]
        variant(
            "an operation gets another parent",
            lambda ev: ev[first].update(parent=ev[first]["parent"] + 1 if ev[first]["parent"] == 0 else 0),
        )
    # The models leave open where batches are cut, so a write whose span is
    # dropped from one batch's links could have gone into another batch that
    # references the same span. Drop only a link no other batch references:
    # then no cut explains the broken trace.
    batches = [i for i in instrumented if events[i]["name"] == "BulkWriter.Commit"]

    def referenced_elsewhere(i: int, span: int) -> bool:
        return any(span == events[j]["parent"] or span in events[j]["links"] for j in batches if j != i)

    lonely = [(i, span) for i in batches for span in sorted(events[i]["links"]) if not referenced_elsewhere(i, span)]
    if lonely:
        at, span = lonely[0]
        variant("a batch loses a link", lambda ev: ev[at].update(links=ev[at]["links"] - {span}))
    return out


# --- Main ----------------------------------------------------------------------------------


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--lang", action="append", required=True, choices=["python", "ruby", "php"])
    parser.add_argument("--random", type=int, default=5, help="random scenarios per model (default 5)")
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--self-test", action="store_true", help="also check that broken traces are rejected")
    args = parser.parse_args(argv)

    failed = False
    for lang in args.lang:
        for name, model, scenario in scenarios(lang, args.random, args.seed):
            obs = observe(lang, scenario, "normal")
            if obs.get("unsupported"):
                print(f"{lang:6} {name}: skipped (not available in {lang})")
                continue
            trace = trace_of(model, obs, lang)
            verdict = run_tlc(trace)
            if verdict.accepted:
                print(f"{lang:6} {name}: accepted by {model} ({verdict.total} events)")
            else:
                failed = True
                event = trace.events[verdict.matched]
                print(
                    f"{lang:6} {name}: REJECTED by {model} at event {verdict.matched + 1} of "
                    f"{verdict.total}: {tla(event)}"
                )
                print("         scenario: " + json.dumps(scenario))
                continue
            if args.self_test:
                for label, broken in broken_versions(trace):
                    if run_tlc(broken).accepted:
                        failed = True
                        print(f"         SELF-TEST FAILED: accepted a trace where {label}")
                    else:
                        print(f"         rejected, as it should be, when {label}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
