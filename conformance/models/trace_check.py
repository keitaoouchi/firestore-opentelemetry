"""Trace validation: are the traces the packages record behaviours LazyRead allows?

Runs lazy-read scenarios through the conformance runner, turns each observation
into a sequence of events, and asks TLC whether some behaviour of LazyRead.tla
produces exactly those events.

Usage:
    python conformance/models/trace_check.py --lang python [--random N]
    python conformance/models/trace_check.py --lang python --self-test

TLC comes from tla2tools.jar: set TLA2TOOLS_JAR to its path.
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
LAZY_STEPS = {"app_span", "query.open", "read", "close", "drop", "doc.get"}
LANGS_WITH_LAZY_QUERIES = {"python"}


class OutOfScope(Exception):
    """The observation holds something the model does not describe."""


@dataclass
class Trace:
    model: str
    events: list[dict[str, Any]]
    constants: dict[str, Any]


def _event(kind: str, **fields: Any) -> dict[str, Any]:
    return {"kind": kind, "name": "", "parent": 0, "span": 0, "links": frozenset(), "doc": "", **fields}


def _span_events(obs: dict[str, Any], names: set[str]) -> tuple[list[tuple[int, dict[str, Any]]], dict[str, int]]:
    spans = sorted(obs["spans"], key=lambda s: s["start"])
    ids = {s["id"]: n for n, s in enumerate(spans, start=1)}
    timed = []
    for span in spans:
        name = "app" if span["foreign"] else span["name"]
        if name not in names:
            raise OutOfScope(f"span {span['name']!r}")
        if span["parent"] is not None and span["parent"] not in ids:
            raise OutOfScope(f"span {span['name']!r} has unknown parent {span['parent']!r}")
        parent = ids[span["parent"]] if span["parent"] else 0
        links = frozenset(ids[link] for link in span["links"])
        timed.append((span["start"], _event("start", name=name, parent=parent, links=links)))
        if span["end_calls"] > 0:
            if span["end"] is None:
                raise OutOfScope(f"span {span['name']!r} ended without an end timestamp")
            for _ in range(span["end_calls"]):
                timed.append((span["end"], _event("end", span=ids[span["id"]])))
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
        },
    )


def _escape_tla_string(value: str) -> str:
    escaped = value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t")
    return f'"{escaped}"'


def tla(value: Any) -> str:
    if isinstance(value, bool):
        return "TRUE" if value else "FALSE"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, str):
        return _escape_tla_string(value)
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
    if not jar or not Path(jar).is_file():
        sys.exit("Set TLA2TOOLS_JAR to the path of an existing tla2tools.jar.")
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
            timeout=120,
            check=False,
        )
    out = proc.stdout + proc.stderr
    if "Invariant NotAccepted is violated" in out:
        return Verdict(True, len(trace.events), len(trace.events), out)
    found = re.search(r'<<"matched", (\d+), "of", (\d+)>>', out)
    if not found:
        raise RuntimeError(f"TLC failed:\n{out}")
    return Verdict(False, int(found[1]), int(found[2]), out)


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
                reads = rng.randint(0, 4)
                for _ in range(reads):
                    out.append({"do": "read", "handle": handle, "count": 1})
                out.append({"do": "close" if reads > 0 else "drop", "handle": handle})
        return out

    return {"seed": SEED, "steps": steps(0)}


def uses_only(scenario: dict[str, Any], allowed: set[str]) -> bool:
    def walk(steps: list[dict[str, Any]]) -> bool:
        return all(s["do"] in allowed and walk(s.get("steps", [])) for s in steps)

    return walk(scenario["steps"])


def scenarios(lang: str, count: int, seed: int) -> list[tuple[str, str, dict[str, Any]]]:
    if lang not in LANGS_WITH_LAZY_QUERIES:
        return []
    found = []
    for file in sorted((HERE.parent / "scenarios").glob("*.json")):
        scenario = json.loads(file.read_text())
        if uses_only(scenario, LAZY_STEPS):
            found.append((file.stem, "LazyRead", scenario))
    rng = random.Random(seed)
    for n in range(count):
        found.append((f"random-lazy-{n}", "LazyRead", random_lazy_scenario(rng)))
    return found


def broken_versions(trace: Trace) -> list[tuple[str, Trace]]:
    out = []
    events = trace.events
    span_names: dict[int, str] = {}
    span_id = 0
    for e in events:
        if e["kind"] == "start":
            span_id += 1
            span_names[span_id] = e["name"]
    instrumented = [i for i, e in enumerate(events) if e["kind"] == "start" and e["name"] != "app"]
    inst_ends = [i for i, e in enumerate(events) if e["kind"] == "end" and span_names.get(e["span"]) != "app"]

    def variant(label: str, change: Any) -> None:
        broken = copy.deepcopy(trace)
        change(broken.events)
        out.append((label, broken))

    if inst_ends:
        variant("a span never ends", lambda ev: ev.pop(inst_ends[-1]))
        variant("a span ends twice", lambda ev: ev.insert(inst_ends[0] + 1, dict(ev[inst_ends[0]])))
    if instrumented:
        first = instrumented[0]
        first_span_id = sum(1 for e in events[: first + 1] if e["kind"] == "start")
        other_parent = 0 if events[first]["parent"] != 0 else (first_span_id - 1 if first_span_id > 1 else first_span_id + 1)
        variant(
            "an operation gets another parent",
            lambda ev: ev[first].update(parent=other_parent),
        )
    return out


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
            try:
                trace = lazy_trace(obs)
            except OutOfScope as exc:
                failed = True
                print(f"{lang:6} {name}: FAILED (out of scope: {exc})")
                continue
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
