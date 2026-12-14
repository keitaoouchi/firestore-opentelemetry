"""Random scenarios: Hypothesis writes the scenarios, the checker judges them.

Each example is a scenario built from the same steps as scenarios/*.json, run
against one language. When an invariant breaks, Hypothesis shrinks the scenario
to the fewest, simplest steps that still break it, and prints it as JSON that
can be saved under scenarios/ as a regression test.

    CONFORMANCE_LANG=ruby python -m pytest conformance/test_random.py
    CONFORMANCE_EXAMPLES=500 CONFORMANCE_LANG=php python -m pytest conformance/test_random.py

Violations that known-violations.json lists for the language, in any scenario,
are tolerated here: a random scenario cannot tell which listed bug it hit.
"""

from __future__ import annotations

import json
import os
from typing import Any

from hypothesis import HealthCheck, given, note, settings
from hypothesis import strategies as st

from check import HERE, run_scenario

LANG = os.environ.get("CONFORMANCE_LANG", "python")
EXAMPLES = int(os.environ.get("CONFORMANCE_EXAMPLES", "25"))

# What each package's target library lacks (see the README's scenario table).
UNAVAILABLE = {
    "php": {"query.open", "read", "close", "batch.commit"},
    "ruby": {"read", "close"},
}

KNOWN = {
    invariant
    for invariants in json.loads((HERE / "known-violations.json").read_text()).get(LANG, {}).values()
    for invariant in invariants
}

SEED = ["cities/tokyo", "cities/osaka", "cities/kyoto"]
PATHS = st.sampled_from([*SEED, "cities/nara"])
SPAN_NAMES = st.sampled_from(["request", "job", "handler"])
RPCS = st.sampled_from(["BatchGetDocuments", "Commit", "RunQuery", "RunAggregationQuery", "BatchWrite", "BeginTransaction"])


def available(do: str) -> bool:
    return do not in UNAVAILABLE.get(LANG, set())


@st.composite
def transaction(draw: st.DrawFn) -> dict[str, Any]:
    body = draw(
        st.lists(
            st.one_of(
                st.builds(lambda p: {"do": "tx.get", "path": p}, PATHS),
                st.builds(lambda p: {"do": "tx.set", "path": p}, PATHS),
            ),
            min_size=1,
            max_size=3,
        )
    )
    if draw(st.booleans()):
        body.append({"do": "tx.fail"})
    return {"do": "transaction", "steps": body}


bulk = st.builds(
    lambda writes: {"do": "bulk", "writes": writes},
    st.lists(
        st.fixed_dictionaries({"path": PATHS}, optional={"app_span": st.sampled_from(["first", "second"])}),
        min_size=1,
        max_size=4,
    ),
)

simple_step = st.one_of(
    st.builds(lambda do, p: {"do": do, "path": p},
              st.sampled_from(["doc.get", "doc.create", "doc.set", "doc.update", "doc.delete"]), PATHS),
    st.just({"do": "col.add", "path": "cities"}),
    st.just({"do": "query.get", "path": "cities"}),
    st.builds(lambda n: {"do": "query.each", "path": "cities", "user_span": n}, SPAN_NAMES),
    st.just({"do": "aggregate.get", "path": "cities"}),
    st.builds(lambda ps: {"do": "batch.commit", "paths": ps}, st.lists(PATHS, min_size=1, max_size=3)),
    transaction(),
    bulk,
    st.builds(lambda rpc: {"do": "fail_next", "rpc": rpc}, RPCS),
).filter(lambda s: available(s["do"]))


@st.composite
def steps(draw: st.DrawFn, depth: int = 0) -> list[dict[str, Any]]:
    """Steps, possibly nested in application spans, with lazy queries opened, read and dropped."""
    out: list[dict[str, Any]] = []
    for _ in range(draw(st.integers(min_value=1, max_value=4))):
        kind = draw(st.sampled_from(["simple", "simple", "span", "lazy"] if depth < 2 else ["simple", "lazy"]))
        if kind == "span":
            out.append({"do": "app_span", "name": draw(SPAN_NAMES), "steps": draw(steps(depth + 1))})
        elif kind == "lazy" and available("query.open"):
            handle = f"q{depth}_{len(out)}"
            out.append({"do": "query.open", "path": "cities", "as": handle})
            if available("read"):
                reads = draw(st.integers(min_value=0, max_value=2))
                for _ in range(reads):
                    out.append({"do": "read", "handle": handle, "count": 1})
                    if draw(st.booleans()):
                        out.append(draw(simple_step))
                out.append({"do": "close" if reads > 0 else "drop", "handle": handle})
            else:
                out.append({"do": "drop", "handle": handle})
        else:
            out.append(draw(simple_step))
    return out


scenarios = st.builds(lambda s: {"seed": SEED, "steps": s}, steps())


@settings(max_examples=EXAMPLES, deadline=None, suppress_health_check=[HealthCheck.too_slow])
@given(scenarios)
def test_invariants_hold(scenario: dict[str, Any]) -> None:
    note(json.dumps(scenario, indent=2))
    violations = run_scenario(LANG, scenario)
    assert violations is not None, f"{LANG} cannot run a generated scenario"
    unexpected = [str(v) for v in violations if v.invariant not in KNOWN]
    assert not unexpected, "\n".join(unexpected)
