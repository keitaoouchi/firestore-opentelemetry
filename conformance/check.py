"""Checks the invariants in invariants.md against what a language runner observed.

A runner executes one scenario against its package's fake Firestore client and
prints an observation: every span it saw, the current span before and after
each step, the RPCs the fake received, and each step's result. This module
judges observations; it knows nothing about any one language.

Usage:
    python check.py --lang python [--lang ruby ...] [scenario.json ...]

With no scenario files, every file in scenarios/ is checked. The exit status is
non-zero when an invariant is violated that known-violations.json does not
list, or when a listed violation no longer occurs.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from collections.abc import Iterator
from dataclasses import dataclass, field
from itertools import combinations
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent

Observation = dict[str, Any]
Span = dict[str, Any]
Step = dict[str, Any]


@dataclass(frozen=True)
class Violation:
    invariant: str
    message: str

    def __str__(self) -> str:
        return f"{self.invariant}: {self.message}"


@dataclass
class Trace:
    """An observation, indexed for lookups."""

    obs: Observation
    spans: dict[str, Span] = field(init=False)
    steps: list[Step] = field(init=False)

    def __post_init__(self) -> None:
        self.spans = {s["id"]: s for s in self.obs["spans"]}
        self.steps = list(self.obs["steps"])

    def instrumentation_spans(self) -> list[Span]:
        return [s for s in self.obs["spans"] if not s["foreign"]]

    def is_rpc(self, span_id: str | None) -> bool:
        span = self.spans.get(span_id) if span_id else None
        return bool(span) and not span["foreign"] and span["kind"] == "client"

    def is_operation(self, span_id: str | None) -> bool:
        span = self.spans.get(span_id) if span_id else None
        return bool(span) and not span["foreign"] and span["kind"] == "internal"

    def name(self, span_id: str | None) -> str:
        if span_id is None:
            return "(none)"
        span = self.spans.get(span_id)
        return span["name"] if span else f"(unknown span {span_id})"

    def step_at(self, tick: int) -> Step | None:
        """The innermost step active at `tick`."""
        found = None
        for step in self.steps:
            if step["start"] <= tick <= step["end"] and (found is None or step["start"] >= found["start"]):
                found = step
        return found

    def step_of(self, span: Span) -> Step | None:
        """The innermost step during which the span started."""
        return self.step_at(span["start"])

    def attempts_of(self, step: Step) -> list[dict[str, Any]]:
        """RPC dispatches on the fake whose tick falls in `step`."""
        return [a for a in self.obs.get("rpc_attempts", []) if self.step_at(a["at"]) is step]

    def client_covering(self, attempt: dict[str, Any]) -> list[Span]:
        """Client spans matching an RPC attempt's name and tick window."""
        return [
            s for s in self.instrumentation_spans()
            if s["kind"] == "client"
            and s["name"] == attempt["rpc"]
            and s["start"] <= attempt["at"] <= (s["end"] if s["end"] is not None else float("inf"))
        ]

    def parent(self, span: Span) -> Span | None:
        return self.spans.get(span["parent"]) if span["parent"] else None


def _check_one(trace: Trace, *, scenario: dict[str, Any] | None = None,
               table: Table | None = None) -> list[Violation]:
    violations = [
        *_observation_is_complete(trace),
        *_i1_ends_once(trace),
        *_i2_parents(trace),
        *_i3_context_restored(trace),
        *_i4_user_code(trace),
        *_i5_one_span_per_call(trace),
        *_i6_rpc_within_operation(trace),
        *_i7_errors(trace),
        *_i8_bulk_writer(trace),
    ]
    if scenario is not None:
        violations += _i5_expected_trees(trace, scenario, table or load_table())
    return violations


def check(normal: Observation, *, uninstrumented: Observation | None = None,
          double: Observation | None = None, scenario: dict[str, Any] | None = None,
          table: Table | None = None) -> list[Violation]:
    """Every violation of I1 to I9 in one scenario's observations.

    The expected span trees (I5) are compared only when the scenario is given; the table
    defaults to operations.md.
    """
    loaded = table if table is not None else (load_table() if scenario is not None else None)
    trace = Trace(normal)
    violations = _check_one(trace, scenario=scenario, table=loaded)
    if double is not None:
        double_trace = Trace(double)
        violations += _i5_double_install(trace, double_trace)
        for v in _check_one(double_trace, scenario=scenario, table=loaded):
            if v not in violations:
                violations.append(v)
        if uninstrumented is not None:
            for v in _i9_no_behaviour_change(double_trace, Trace(uninstrumented)):
                if v not in violations:
                    violations.append(v)
    if uninstrumented is not None:
        violations += _i9_no_behaviour_change(trace, Trace(uninstrumented))
    return violations


def _observation_is_complete(t: Trace) -> Iterator[Violation]:
    """Every span a span refers to must be in the observation; otherwise the runner lost it."""
    for span in t.obs["spans"]:
        for ref in [span["parent"], *span["links"]]:
            if ref is not None and ref not in t.spans:
                yield Violation("runner", f"{span['name']} refers to span {ref!r}, which the runner did not report")


def _i1_ends_once(t: Trace) -> Iterator[Violation]:
    for span in t.instrumentation_spans():
        if span["end_calls"] != 1:
            yield Violation("I1", f"{span['name']} ended {span['end_calls']} times")


def _i2_parents(t: Trace) -> Iterator[Violation]:
    for span in t.instrumentation_spans():
        parent = t.parent(span)
        if parent is not None and t.is_rpc(parent["id"]):
            yield Violation("I2", f"{span['name']} has RPC span {parent['name']} as its parent")
            continue
        if span["kind"] == "client":
            if parent is not None and not parent["foreign"]:
                if parent["start"] > span["start"] or (parent["end"] is not None and span["start"] > parent["end"]):
                    yield Violation("I2", f"RPC span {span['name']} started outside its parent {parent['name']}")
                continue
            step = t.step_of(span)
            if step is None:
                yield Violation("I2", f"RPC span {span['name']} started outside every step")
                continue
            expected = step["before"]
            if span["parent"] != expected:
                yield Violation(
                    "I2",
                    f"RPC span {span['name']} (step {step['id']} {step['do']}) has parent {t.name(span['parent'])}, "
                    f"expected the span current at the call, {t.name(expected)}",
                )
            continue
        if span["name"] == "BulkWriter.Commit":
            continue  # I8
        step = t.step_of(span)
        if step is None:
            yield Violation("I2", f"{span['name']} started outside every step")
            continue
        if parent is not None and not parent["foreign"]:
            if t.step_of(parent) is not step:
                yield Violation(
                    "I2",
                    f"{span['name']} (step {step['id']} {step['do']}) has parent {parent['name']} from another step",
                )
            continue
        expected = step["before"]
        if span["parent"] != expected:
            yield Violation(
                "I2",
                f"{span['name']} (step {step['id']} {step['do']}) has parent {t.name(span['parent'])}, "
                f"expected the span current at the call, {t.name(expected)}",
            )


def _i3_context_restored(t: Trace) -> Iterator[Violation]:
    for step in t.steps:
        if step["before"] != step["after"]:
            yield Violation(
                "I3",
                f"step {step['id']} {step['do']} left {t.name(step['after'])} current, "
                f"expected {t.name(step['before'])}",
            )


def _i4_user_code(t: Trace) -> Iterator[Violation]:
    for step in t.steps:
        for user in step.get("user_code", []):
            current = user["current"]
            if t.is_rpc(current):
                yield Violation("I4", f"user code in step {step['id']} {step['do']} runs inside RPC span {t.name(current)}")
            elif user["form"] == "block":
                if not t.is_operation(current):
                    yield Violation(
                        "I4",
                        f"block in step {step['id']} {step['do']} runs inside {t.name(current)}, "
                        "expected the operation span",
                    )
            elif current != step["before"]:
                yield Violation(
                    "I4",
                    f"loop body in step {step['id']} {step['do']} runs inside {t.name(current)}, "
                    f"expected the caller's span {t.name(step['before'])}",
                )


def _i5_one_span_per_call(t: Trace) -> Iterator[Violation]:
    for span in t.instrumentation_spans():
        parent = t.parent(span)
        if (
            parent is not None
            and not parent["foreign"]
            and parent["kind"] == "internal"
            and span["kind"] == "internal"
            and parent["name"] == span["name"]
            and t.step_of(parent) is t.step_of(span)
        ):
            yield Violation("I5", f"{span['name']} is nested in another {parent['name']}")


def _tree(t: Trace) -> list[str]:
    """The instrumentation spans as indented names, children in start order."""
    children: dict[str | None, list[Span]] = {}
    for span in sorted(t.instrumentation_spans(), key=lambda s: s["start"]):
        parent = span["parent"] if t.spans.get(span["parent"] or "", {}).get("foreign") is False else None
        children.setdefault(parent, []).append(span)
    lines: list[str] = []

    def walk(parent: str | None, depth: int) -> None:
        for span in children.get(parent, []):
            lines.append("  " * depth + f"{span['name']} ({span['kind']})")
            walk(span["id"], depth + 1)

    walk(None, 0)
    return lines


# The expected operations table (operations.md) -------------------------------------------

@dataclass(frozen=True)
class Node:
    """One line of an expected tree, or one span of an observed one."""

    name: str
    kind: str = ""
    children: tuple[Node, ...] = ()
    repeat: bool = False  # " +": one or more in a row
    optional: bool = False  # " ?": zero or one
    placeholder: bool = False  # "{step}": the trees of the nested steps of that kind
    failed: bool = False  # observed only: the span has status ERROR


# Entry name ("doc.get", "read, first") -> language ("" for every language) -> trees.
Table = dict[str, dict[str, list[Node]]]


def load_table(path: Path = HERE / "operations.md") -> Table:
    table: Table = {}
    heading = None
    lines = path.read_text().splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        if line.startswith("### ") or line.startswith("#### "):
            heading = line.split(" ", 1)[1].strip()
        elif line.startswith("```tree"):
            lang = line[len("```tree"):].strip()
            body = []
            i += 1
            while not lines[i].startswith("```"):
                body.append(lines[i])
                i += 1
            if heading is None:
                raise ValueError(f"{path}: a tree before any heading")
            table.setdefault(heading, {})[lang] = _parse_tree(body)
        i += 1
    return table


def _parse_tree(lines: list[str]) -> list[Node]:
    if [line.strip() for line in lines] == ["(none)"]:
        return []
    parsed = [(len(line) - len(line.lstrip()), line.strip()) for line in lines if line.strip()]

    def build(start: int, end: int, depth: int) -> list[Node]:
        nodes = []
        i = start
        while i < end:
            indent, text = parsed[i]
            if indent != depth:
                raise ValueError(f"bad indentation in expected tree: {text!r}")
            j = i + 1
            while j < end and parsed[j][0] > depth:
                j += 1
            if text.startswith("{") and text.endswith("}"):
                nodes.append(Node(text[1:-1], placeholder=True))
            else:
                repeat, optional = text.endswith(" +"), text.endswith(" ?")
                text = text.removesuffix(" +").removesuffix(" ?")
                name, _, kind = text.rpartition(" (")
                nodes.append(Node(name, kind.rstrip(")"), tuple(build(i + 1, j, depth + 2)), repeat, optional))
            i = j
        return nodes

    return build(0, len(parsed), 0)


def _entry(table: Table, name: str, lang: str) -> list[Node] | None:
    trees = table.get(name)
    if trees is None:
        return None
    return trees.get(lang, trees.get(""))


def _expand(nodes: list[Node], table: Table, lang: str, nested: list[str]) -> list[Node]:
    """Replaces each "{step}" line with the trees of the nested steps of that kind."""
    out: list[Node] = []
    for node in nodes:
        if node.placeholder:
            for index, _ in enumerate(s for s in nested if s == node.name):
                first = _entry(table, f"{node.name}, first", lang) if index == 0 else None
                out += _expand(first if first is not None else _entry(table, node.name, lang) or [],
                               table, lang, nested)
        else:
            out.append(Node(node.name, node.kind, tuple(_expand(list(node.children), table, lang, nested)),
                            node.repeat, node.optional))
    return out


def _matches(expected: list[Node], observed: list[Node], raises: bool = False) -> bool:
    """Whether the observed spans match the expected lines, in order.

    With raises, the step raised: a failed span may end its run of siblings early, and a failed
    span without children matches a line whatever its children.
    """
    if not expected:
        return not observed
    head, rest = expected[0], expected[1:]
    if head.optional and _matches(rest, observed, raises):
        return True
    if not observed or not _same(head, observed[0], raises):
        return False
    if raises and observed[0].failed and len(observed) == 1:
        return True  # the client stopped at this failure
    if head.repeat and _matches(expected, observed[1:], raises):
        return True  # one more of the same
    if head.kind == "client" and observed[0].failed and _matches(expected, observed[1:], raises):
        return True  # a failed attempt, retried
    return _matches(rest, observed[1:], raises)


def _same(expected: Node, observed: Node, raises: bool) -> bool:
    if expected.name != observed.name or expected.kind != observed.kind:
        return False
    if raises and observed.failed and not observed.children:
        return True  # the client rejected the call before sending anything
    return _matches(list(expected.children), list(observed.children), raises)


def _observed_tree(t: Trace, step: Step) -> list[Node]:
    spans = [s for s in t.instrumentation_spans() if t.step_of(s) is step]
    ids = {s["id"] for s in spans}

    def children(parent: str | None) -> tuple[Node, ...]:
        return tuple(
            Node(s["name"], s["kind"], children(s["id"]), failed=s["status"] == "error")
            for s in sorted(spans, key=lambda s: s["start"])
            if (s["parent"] if s["parent"] in ids else None) == parent
        )

    return list(children(None))


def _render(nodes: list[Node], depth: int = 0) -> list[str]:
    if not nodes and depth == 0:
        return ["(none)"]
    lines = []
    for node in nodes:
        if node.placeholder:
            lines.append("  " * depth + "{" + node.name + "}")
            continue
        status = " ERROR" if node.failed else ""
        mark = " +" if node.repeat else " ?" if node.optional else ""
        lines.append("  " * depth + f"{node.name} ({node.kind}){mark}{status}")
        lines += _render(list(node.children), depth + 1)
    return lines


def _scenario_steps(steps: list[dict[str, Any]], prefix: str = "") -> dict[str, dict[str, Any]]:
    """The scenario's steps by the ids runners give them: "0", "0.1", ..."""
    found = {}
    for index, step in enumerate(steps):
        step_id = f"{prefix}{index}"
        found[step_id] = step
        if step["do"] == "app_span":
            found.update(_scenario_steps(step["steps"], f"{step_id}."))
    return found


NOT_COMPARED = {"app_span", "fail_next"}


def _qualifiers(step: Step, source: dict[str, Any], body: list[dict[str, Any]], first: bool) -> list[str]:
    found = []
    if first:
        found.append("first")
    if step.get("error"):
        found.append("raises")
    if step["do"] == "transaction":
        if not any(s["do"] == "tx.get" for s in body):
            found.append("no reads")
        if not any(s["do"] == "tx.set" for s in body):
            found.append("no writes")
    return found


def _select(table: Table, do: str, qualifiers: list[str], lang: str) -> tuple[str, list[Node]] | None:
    """The entry with the most of the step's qualifiers that has a tree for the language."""
    for size in range(len(qualifiers), -1, -1):
        for chosen in combinations(qualifiers, size):
            name = ", ".join([do, *chosen])
            tree = _entry(table, name, lang)
            if tree is not None:
                return name, tree
    return None


def _i5_expected_trees(t: Trace, scenario: dict[str, Any], table: Table) -> Iterator[Violation]:
    lang = t.obs.get("language", "")
    by_id = _scenario_steps(scenario["steps"])
    read_handles: set[str] = set()
    has_attempts = "rpc_attempts" in t.obs
    for step in t.steps:
        if step["do"] in NOT_COMPARED:
            continue
        source = by_id.get(step["id"], {})
        first = False
        if step["do"] == "query.open":
            read_handles.discard(source.get("as"))  # a handle name may be reused for a new query
        if step["do"] == "read":
            first = source.get("handle") not in read_handles
            read_handles.add(source.get("handle"))
            if step.get("error"):
                read_handles.discard(source.get("handle"))  # a read after it may start again
        body = source.get("steps", [])
        if step["do"] == "transaction":
            fails = [i for i, s in enumerate(body) if s["do"] == "tx.fail"]
            body = body[: fails[0]] if fails else body
        selected = _select(table, step["do"], _qualifiers(step, source, body, first), lang)
        if selected is None:
            yield Violation("I5", f"operations.md has no tree for step {step['do']!r}")
            continue
        observed = _observed_tree(t, step)
        attempts = t.attempts_of(step) if has_attempts else []
        if has_attempts:
            for attempt in attempts:
                if not t.client_covering(attempt):
                    yield Violation(
                        "I5",
                        f"step {step['id']} ({step['do']}) dispatched {attempt['rpc']} at {attempt['at']} "
                        "without a covering RPC span",
                    )
        if step.get("error") and not observed:
            if attempts:
                yield Violation(
                    "I5",
                    f"step {step['id']} ({step['do']}) sent RPCs {[a['rpc'] for a in attempts]} but emitted no spans",
                )
            continue  # rejected before it started an operation
        name, tree = selected
        nested = [s["do"] for s in body]
        # A body that raises stops at the step that raised, which the observation does not
        # name, so any shorter run of the nested steps is accepted too.
        runs = range(len(nested), -1, -1) if step.get("error") else [len(nested)]
        candidates = [_expand(tree, table, lang, nested[:n]) for n in runs]
        if not any(_matches(expected, observed, bool(step.get("error"))) for expected in candidates):
            yield Violation(
                "I5",
                f"step {step['id']} ({name}) does not match operations.md:\n  expected: "
                + "\n            ".join(_render(candidates[0])) + "\n  observed: "
                + "\n            ".join(_render(observed)),
            )


def _i5_double_install(t: Trace, double: Trace) -> Iterator[Violation]:
    once, twice = _tree(t), _tree(double)
    if once != twice:
        yield Violation("I5", "enabling the instrumentation twice changes the spans:\n  once:  "
                        + "\n         ".join(once) + "\n  twice: " + "\n         ".join(twice))
    if t.obs.get("rpcs") != double.obs.get("rpcs"):
        yield Violation("I5", f"enabling the instrumentation twice changes the RPCs: {t.obs.get('rpcs')} vs {double.obs.get('rpcs')}")


def _i6_rpc_within_operation(t: Trace) -> Iterator[Violation]:
    for span in t.instrumentation_spans():
        parent = t.parent(span)
        if span["kind"] != "client" or parent is None or not t.is_operation(parent["id"]):
            continue
        if span["end"] is None or parent["end"] is None:
            continue  # I1 reports it
        if span["start"] < parent["start"] or span["end"] > parent["end"]:
            yield Violation("I6", f"{span['name']} does not fall within {parent['name']}")


def _i7_errors(t: Trace) -> Iterator[Violation]:
    for span in t.instrumentation_spans():
        exceptions = [e for e in span["events"] if e["name"] == "exception"]
        has_error_type = "error.type" in span["attributes"]
        if span["status"] != "error" and not exceptions and not has_error_type:
            continue
        if span["status"] != "error":
            yield Violation("I7", f"{span['name']} recorded exception data with status {span['status']!r}")
        if len(exceptions) != 1:
            yield Violation("I7", f"{span['name']} has {len(exceptions)} exception events")
        error_type = span["attributes"].get("error.type")
        if error_type is None:
            yield Violation("I7", f"{span['name']} has no error.type")
        elif exceptions and error_type != exceptions[0]["attributes"].get("exception.type"):
            yield Violation(
                "I7",
                f"{span['name']} has error.type {error_type!r} but exception.type "
                f"{exceptions[0]['attributes'].get('exception.type')!r}",
            )

    has_attempts = "rpc_attempts" in t.obs
    if has_attempts:
        for attempt in t.obs["rpc_attempts"]:
            if not attempt.get("failed"):
                continue
            covering = t.client_covering(attempt)
            if covering and not any(cs["status"] == "error" for cs in covering):
                yield Violation(
                    "I7",
                    f"failed RPC attempt {attempt['rpc']} at {attempt['at']} was not recorded as ERROR",
                )

    for step in t.steps:
        if not step.get("error"):
            continue
        is_bg_bulk = step["do"] == "bulk" and step.get("batch_thread") != "caller"
        prior_ending = [
            s for s in t.instrumentation_spans()
            if s["start"] < step["start"]
            and s["end"] is not None
            and step["start"] <= s["end"] <= step["end"]
            and not (is_bg_bulk and s["name"] == "BulkWriter.Commit")
        ]
        prior_ids = {s["id"] for s in prior_ending}
        for span in prior_ending:
            if span["status"] != "error":
                yield Violation("I7", f"{span['name']} did not record the {step['error']['type']} of step {step['id']}")
            elif span["parent"] not in prior_ids and span["attributes"].get("error.type") not in (None, step["error"]["type"]):
                yield Violation(
                    "I7",
                    f"{span['name']} has error.type {span['attributes'].get('error.type')!r}, "
                    f"but the caller received {step['error']['type']!r}",
                )

        roots = [
            s for s in t.instrumentation_spans()
            if t.step_of(s) is step
            and not t.is_operation(s["parent"])
            and not t.is_rpc(s["parent"])
            and not (is_bg_bulk and s["name"] == "BulkWriter.Commit")
        ]
        for root in roots:
            if root["status"] != "error":
                yield Violation("I7", f"{root['name']} did not record the {step['error']['type']} of step {step['id']}")
            elif root["attributes"].get("error.type") not in (None, step["error"]["type"]):
                yield Violation(
                    "I7",
                    f"{root['name']} has error.type {root['attributes'].get('error.type')!r}, "
                    f"but the caller received {step['error']['type']!r}",
                )

        if has_attempts:
            for attempt in t.attempts_of(step):
                if not attempt.get("failed"):
                    continue
                for cs in t.client_covering(attempt):
                    if cs["end"] is None or not (step["start"] <= cs["end"] <= step["end"]):
                        continue
                    cur: Span | None = cs
                    while cur is not None and not cur["foreign"]:
                        if is_bg_bulk and cur["name"] == "BulkWriter.Commit":
                            break
                        if cur["end"] is not None and step["start"] <= cur["end"] <= step["end"] and cur["status"] != "error":
                            yield Violation(
                                "I7",
                                f"{cur['name']} did not record the error from failed {attempt['rpc']} in step {step['id']}",
                            )
                        cur = t.parent(cur)


def _i8_bulk_writer(t: Trace) -> Iterator[Violation]:
    for step in t.steps:
        if step["do"] != "bulk":
            continue
        batches = [s for s in t.instrumentation_spans() if s["name"] == "BulkWriter.Commit" and t.step_of(s) is step]
        if not batches:
            if step.get("error") is None:  # PHP rejects two writes to one document before sending any
                yield Violation("I8", f"step {step['id']} produced no BulkWriter.Commit span")
            continue
        if step.get("batch_thread") == "caller":
            # Committed synchronously by close(), flush(), or a threshold write: I2 applies.
            for batch in batches:
                if batch["links"]:
                    yield Violation("I8", "BulkWriter.Commit in caller mode must not have links")
                trigger = next(
                    (
                        w for w in step.get("writes", [])
                        if w.get("start") is not None and w.get("end") is not None and w["start"] <= batch["start"] <= w["end"]
                    ),
                    None,
                )
                expected = trigger["current"] if trigger is not None else step["before"]
                if batch["parent"] != expected:
                    yield Violation(
                        "I8",
                        f"BulkWriter.Commit has parent {t.name(batch['parent'])}, "
                        f"expected {t.name(expected)}",
                    )
            continue
        # The span current at each write, in order; None where no span was current.
        enqueued = [w["current"] for w in step["writes"]]
        for batch in batches:
            links = batch["links"]
            if len(links) != len(set(links)):
                yield Violation("I8", "BulkWriter.Commit links a span more than once")
            if batch["parent"] in links:
                yield Violation("I8", "BulkWriter.Commit links its own parent")
            if not (set(links) | {batch["parent"]}) <= set(enqueued):
                yield Violation("I8", "BulkWriter.Commit refers to a span that enqueued none of its writes")
        if len(batches) > 1:
            # Which write went into which batch is not observed; check only that every span is referred to.
            referred = {s for b in batches for s in [b["parent"], *b["links"]] if s is not None}
            if referred != set(enqueued) - {None}:
                yield Violation("I8", f"the batches refer to {sorted(t.name(s) for s in referred)}, "
                                      f"expected {sorted(t.name(s) for s in set(enqueued) - {None})}")
            continue
        (batch,) = batches
        expected_links = set(enqueued[1:]) - {None, enqueued[0]}
        if batch["parent"] != enqueued[0]:
            yield Violation(
                "I8",
                f"BulkWriter.Commit has parent {t.name(batch['parent'])}, "
                f"expected {t.name(enqueued[0])}, current at the first write",
            )
        if set(batch["links"]) != expected_links:
            yield Violation(
                "I8",
                f"BulkWriter.Commit links {sorted(t.name(s) for s in batch['links'])}, "
                f"expected {sorted(t.name(s) for s in expected_links)}",
            )


def _i9_no_behaviour_change(t: Trace, plain: Trace) -> Iterator[Violation]:
    if t.obs["rpcs"] != plain.obs["rpcs"]:
        yield Violation("I9", f"RPCs differ: {t.obs['rpcs']} with the instrumentation, {plain.obs['rpcs']} without")
    for a, b in zip(t.steps, plain.steps, strict=True):
        if a.get("result") != b.get("result"):
            yield Violation("I9", f"step {a['id']} {a['do']} returns {a.get('result')!r}, {b.get('result')!r} without")
        if a.get("error") != b.get("error"):
            yield Violation("I9", f"step {a['id']} {a['do']} raises {a.get('error')!r}, {b.get('error')!r} without")
        if bool(a.get("exhausted")) != bool(b.get("exhausted")):
            yield Violation("I9", f"step {a['id']} {a['do']} exhausted={bool(a.get('exhausted'))}, {bool(b.get('exhausted'))} without")


# Running the language runners

RUNNERS: dict[str, dict[str, Any]] = {
    "python": {
        "cwd": ROOT / "python",
        "cmd": [os.environ.get("CONFORMANCE_PYTHON", sys.executable), str(HERE / "runners/python/runner.py")],
    },
    "ruby": {
        "cwd": ROOT / "ruby",
        "cmd": ["bundle", "exec", "ruby", str(HERE / "runners/ruby/runner.rb")],
    },
    "php": {
        "cwd": ROOT / "php",
        "cmd": ["php", str(HERE / "runners/php/runner.php")],
    },
}

MODES = ("normal", "uninstrumented", "double")


def observe(lang: str, scenario: dict[str, Any], mode: str) -> Observation:
    runner = RUNNERS[lang]
    proc = subprocess.run(
        [*runner["cmd"], mode],
        cwd=runner["cwd"],
        input=json.dumps(scenario),
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"{lang} runner failed ({mode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


def run_scenario(lang: str, scenario: dict[str, Any]) -> list[Violation] | None:
    """The violations in one scenario, or None when the language cannot run it."""
    normal = observe(lang, scenario, "normal")
    if normal.get("unsupported"):
        return None
    return check(
        normal,
        uninstrumented=observe(lang, scenario, "uninstrumented"),
        double=observe(lang, scenario, "double"),
        scenario=scenario,
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--lang", action="append", choices=sorted(RUNNERS), required=True)
    parser.add_argument("scenarios", nargs="*", type=Path)
    args = parser.parse_args(argv)

    files = args.scenarios or sorted((HERE / "scenarios").glob("*.json"))
    known = json.loads((HERE / "known-violations.json").read_text())
    failed = False
    for lang in args.lang:
        for file in files:
            scenario = json.loads(file.read_text())
            name = file.stem
            violations = run_scenario(lang, scenario)
            if violations is None:
                print(f"{lang:6} {name}: skipped (not available in {lang})")
                continue
            expected = set(known.get(lang, {}).get(name, []))
            found = {v.invariant for v in violations}
            unexpected = [v for v in violations if v.invariant not in expected]
            fixed = expected - found
            if unexpected or fixed:
                failed = True
                print(f"{lang:6} {name}: FAIL")
                for v in unexpected:
                    print(f"         {v}")
                for inv in sorted(fixed):
                    print(f"         {inv} no longer violated: remove it from known-violations.json")
            elif expected:
                print(f"{lang:6} {name}: ok (known violations: {', '.join(sorted(expected))})")
            else:
                print(f"{lang:6} {name}: ok")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
