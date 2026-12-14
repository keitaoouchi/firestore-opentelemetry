"""Model-check the span model, then break it on purpose.

First, TLC explores every behaviour of the model configuration and must find
no violation. Then each mutant below changes one line of the model into a
plausible mistake, and TLC must find a counter-example for every one of them.

Usage:
    python conformance/models/check_models.py [--mutants-only | --no-mutants]

TLC comes from tla2tools.jar: set TLA2TOOLS_JAR to its path.
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

HERE = Path(__file__).resolve().parent

CONFIGS = [
    ("LazyRead", "LazyRead.cfg"),
]


@dataclass
class Mutant:
    model: str
    config: str
    label: str
    old: str
    new: str
    in_config: bool = False


MUTANTS = [
    Mutant(
        "LazyRead",
        "LazyRead.cfg",
        "closing a query ends the operation before its RPC",
        'CloseOrExhaust(x) ==\n    /\\ ~Busy /\\ q[x] = "reading"\n    /\\ End(rpc[x])',
        'CloseOrExhaust(x) ==\n    /\\ ~Busy /\\ q[x] = "reading"\n    /\\ End(op[x])',
    ),
    Mutant(
        "LazyRead",
        "LazyRead.cfg",
        "the RPC span is parented to the caller's span",
        'Start("RunQuery", op[x])',
        'Start("RunQuery", Top)',
    ),
    Mutant(
        "LazyRead",
        "LazyRead.cfg",
        "closing a query does not end its operation span",
        'CloseOrExhaustEnd(x) ==\n    /\\ q[x] = "ending"\n    /\\ End(op[x])',
        'CloseOrExhaustEnd(x) ==\n    /\\ q[x] = "ending"\n    /\\ UNCHANGED spans',
    ),
    Mutant(
        "LazyRead",
        "LazyRead.cfg",
        "the first read leaves its span in the caller's context",
        '    /\\ q\' = [q EXCEPT ![x] = "starting"]\n    /\\ UNCHANGED <<ctx,',
        "    /\\ q' = [q EXCEPT ![x] = \"starting\"]\n    /\\ ctx' = Append(ctx, NewId)\n    /\\ UNCHANGED <<",
    ),
]

VIOLATION = re.compile(r"Error: (Invariant \w+ is violated|Temporal property \w+ was violated)")


def tlc(model: str, config: str, model_src: str | None = None, config_src: str | None = None) -> tuple[int, str]:
    jar = os.environ.get("TLA2TOOLS_JAR")
    if not jar or not Path(jar).is_file():
        sys.exit("Set TLA2TOOLS_JAR to the path of an existing tla2tools.jar.")
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        (work / f"{model}.tla").write_text(model_src or (HERE / f"{model}.tla").read_text())
        (work / config).write_text(config_src or (HERE / config).read_text())
        # -deadlock: a finished scenario has no next step, which is not an error here.
        result = subprocess.run(
            [
                "java",
                "-XX:+UseParallelGC",
                "-cp",
                jar,
                "tlc2.TLC",
                "-workers",
                "auto",
                "-deadlock",
                "-cleanup",
                "-config",
                config,
                f"{model}.tla",
            ],
            cwd=work,
            capture_output=True,
            text=True,
            timeout=120,
            check=False,
        )
        shutil.rmtree(work / "states", ignore_errors=True)
        return result.returncode, result.stdout + result.stderr


def check_configs() -> bool:
    ok = True
    for model, config in CONFIGS:
        code, out = tlc(model, config)
        states = re.findall(r"^(\d+) states generated, (\d+) distinct states found", out, re.MULTILINE)
        if code == 0 and "Model checking completed. No error has been found." in out:
            print(f"ok        {config}: {int(states[-1][1]):,} distinct states" if states else f"ok        {config}")
        else:
            ok = False
            print(f"FAILED    {config} (exit {code}):\n{out}")
    return ok


def check_mutants() -> bool:
    ok = True
    for m in MUTANTS:
        target = HERE / (m.config if m.in_config else f"{m.model}.tla")
        src = target.read_text()
        if src.count(m.old) != 1:
            ok = False
            print(f"STALE     {m.model}: {m.label} (the line to break was not found exactly once)")
            continue
        broken = src.replace(m.old, m.new)
        code, out = tlc(m.model, m.config, config_src=broken) if m.in_config else tlc(m.model, m.config, model_src=broken)
        found = VIOLATION.search(out)
        if code != 0 and found:
            print(f"caught    {m.model}: {m.label} -> {found[1]}")
        else:
            ok = False
            print(f"MISSED    {m.model}: {m.label} (exit {code}):\n{out}")
    return ok


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--no-mutants", action="store_true", help="only check the model as it is")
    group.add_argument("--mutants-only", action="store_true", help="only check that broken models fail")
    args = parser.parse_args(argv)
    ok = True
    if not args.mutants_only:
        ok = check_configs() and ok
    if not args.no_mutants:
        ok = check_mutants() and ok
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
