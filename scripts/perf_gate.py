#!/usr/bin/env python3
"""Checks release flowdelta timings against scripts/perf-budget.json, and can tighten that budget.

For each budgeted revision range, runs `flowdelta analyze --timings` once to warm up and then `runs` times (5 by
default), and compares the medians with the range's budgets:

- parseAndTriagePerFileMs: the `parseAndTriage` stage divided by the number of files the report lists;
- firstFunctionDeltaMs: the `firstFunctionDelta` stage, from the start of the analysis to its first function delta.

The plan's budgets are under 200 ms per file and under 1 s to the first delta. `--record-improvements` is the
ratchet: it lowers each budget to its median times the budget's `headroom`, rounded up to a whole millisecond, and
never raises one. Loosening a budget is a deliberate edit to the JSON.

Exit status: 0 within budget, 1 over budget, 2 when a run fails or the budget is invalid.

Usage: scripts/perf_gate.py [--binary .build/release/flowdelta] [--repository .] [--budget scripts/perf-budget.json]
                            [--runs N] [--warmup N] [--record-improvements]
"""

from __future__ import annotations

import argparse
import copy
import json
import math
import statistics
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

SCRIPTS = Path(__file__).resolve().parent
METRICS = ("firstFunctionDeltaMs", "parseAndTriagePerFileMs")

# Runs one analysis of a range and returns its `--timings` object and the number of files its report lists.
Runner = Callable[[str, str], "tuple[dict, int]"]


class PerfGateError(Exception):
    """A run failed or the budget file is invalid."""


@dataclass(frozen=True)
class Measurement:
    """The medians of one range's measured runs, by metric."""

    name: str
    files: int
    values: dict


def median(values: list[float]) -> float:
    if not values:
        raise ValueError("median of no values")
    return statistics.median(values)


def parse_timings(standard_error: str) -> dict:
    """The last line of `standard_error` that is a JSON object: what `--timings` writes after any progress."""
    for line in reversed(standard_error.replace("\r", "\n").splitlines()):
        line = line.strip()
        if line.startswith("{") and line.endswith("}"):
            try:
                value = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(value, dict):
                return value
    raise PerfGateError("flowdelta wrote no --timings object to standard error")


def measure(entry: dict, runner: Runner, runs: int, warmup: int) -> Measurement:
    """Runs `entry`'s range `warmup` times unmeasured and then `runs` times, and returns the medians."""
    base, target, name = entry["base"], entry["target"], entry["name"]
    for _ in range(warmup):
        runner(base, target)
    per_file: list[float] = []
    first_delta: list[float] = []
    file_counts: set[int] = set()
    for _ in range(runs):
        timings, files = runner(base, target)
        if files <= 0:
            raise PerfGateError(f"{name}: the report lists no files, so there is no per-file time")
        for key in ("parseAndTriage", "firstFunctionDelta"):
            if not isinstance(timings.get(key), (int, float)):
                raise PerfGateError(f"{name}: --timings has no {key} (does the range change a function?)")
        file_counts.add(files)
        per_file.append(timings["parseAndTriage"] / files)
        first_delta.append(timings["firstFunctionDelta"])
    if len(file_counts) > 1:
        raise PerfGateError(f"{name}: file counts differ between runs: {sorted(file_counts)}")
    return Measurement(
        name,
        file_counts.pop(),
        {"parseAndTriagePerFileMs": median(per_file), "firstFunctionDeltaMs": median(first_delta)},
    )


def evaluate(budget: dict, measurements: list[Measurement]) -> list[str]:
    """A line for each budget a median is over, and for each budgeted range that was not measured."""
    by_name = {measurement.name: measurement for measurement in measurements}
    failures: list[str] = []
    for entry in budget["ranges"]:
        measurement = by_name.get(entry["name"])
        if measurement is None:
            failures.append(f"{entry['name']}: not measured")
            continue
        for metric, limit in sorted(entry["budgets"].items()):
            value = measurement.values[metric]
            if value > limit:
                failures.append(f"{entry['name']}: {metric} {value:.1f} ms is over its {limit:g} ms budget")
    return failures


def ratchet(budget: dict, measurements: list[Measurement]) -> tuple[dict, list[str]]:
    """A copy of `budget` with each limit lowered to its median times `headroom`, rounded up, where that is lower,
    and a line per change. Limits never rise."""
    headroom = budget.get("headroom", 2.0)
    if not isinstance(headroom, (int, float)) or headroom < 1:
        raise PerfGateError(f"headroom must be a number of at least 1, not {headroom!r}")
    tightened = copy.deepcopy(budget)
    by_name = {measurement.name: measurement for measurement in measurements}
    changes: list[str] = []
    for entry in tightened["ranges"]:
        measurement = by_name.get(entry["name"])
        if measurement is None:
            continue
        for metric in sorted(entry["budgets"]):
            limit = entry["budgets"][metric]
            proposed = math.ceil(measurement.values[metric] * headroom)
            if proposed < limit:
                entry["budgets"][metric] = proposed
                changes.append(f"{entry['name']}: {metric} {limit:g} -> {proposed} ms")
    return tightened, changes


def load_budget(path: Path) -> dict:
    try:
        budget = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise PerfGateError(f"cannot read the budget {path}: {error}") from error
    ranges = budget.get("ranges") if isinstance(budget, dict) else None
    if not isinstance(ranges, list) or not ranges:
        raise PerfGateError(f"{path} has no ranges")
    for entry in ranges:
        if not isinstance(entry, dict) or not all(isinstance(entry.get(key), str) for key in ("name", "base", "target")):
            raise PerfGateError(f"{path}: every range needs a name, a base and a target")
        budgets = entry.get("budgets")
        if not isinstance(budgets, dict) or sorted(budgets) != sorted(METRICS):
            raise PerfGateError(f"{path}: {entry['name']} must budget exactly {', '.join(METRICS)}")
        if not all(isinstance(value, (int, float)) and value > 0 for value in budgets.values()):
            raise PerfGateError(f"{path}: {entry['name']} has a budget that is not a positive number")
    return budget


def flowdelta_runner(binary: Path, repository: Path) -> Runner:
    """Runs `binary` on `repository` with summary JSON, which is cheap to write and lists the analyzed files."""

    def run(base: str, target: str) -> tuple[dict, int]:
        with tempfile.TemporaryDirectory(prefix="flowdelta-perf-") as directory:
            report = Path(directory) / "report.json"
            command = [
                str(binary), "analyze", "-C", str(repository), "--format", "json", "--json-detail", "summary",
                "-o", str(report), "--timings", "--", base, target,
            ]
            process = subprocess.run(command, capture_output=True, text=True, check=False)
            if process.returncode != 0:
                raise PerfGateError(
                    f"flowdelta exited {process.returncode} for {base} {target}: {process.stderr.strip()}"
                )
            files = json.loads(report.read_text(encoding="utf-8")).get("files", [])
            return parse_timings(process.stderr), len(files)

    return run


def parse_arguments(arguments: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Check release flowdelta timings against a budget.")
    parser.add_argument("--binary", type=Path, default=SCRIPTS.parent / ".build/release/flowdelta")
    parser.add_argument("--repository", type=Path, default=SCRIPTS.parent)
    parser.add_argument("--budget", type=Path, default=SCRIPTS / "perf-budget.json")
    parser.add_argument("--runs", type=int, help="measured runs per range (default: the budget's runs)")
    parser.add_argument("--warmup", type=int, help="unmeasured runs first (default: the budget's warmup)")
    parser.add_argument(
        "--record-improvements",
        action="store_true",
        help="lower each budget to its median times the headroom where that is tighter; never raise one",
    )
    parsed = parser.parse_args(arguments)
    if parsed.runs is not None and parsed.runs < 1:
        parser.error("--runs must be at least 1")
    if parsed.warmup is not None and parsed.warmup < 0:
        parser.error("--warmup must be 0 or more")
    return parsed


def main(arguments: list[str] | None = None, runner: Runner | None = None) -> int:
    parsed = parse_arguments(arguments)
    try:
        budget = load_budget(parsed.budget)
        runs = parsed.runs if parsed.runs is not None else int(budget.get("runs", 5))
        warmup = parsed.warmup if parsed.warmup is not None else int(budget.get("warmup", 1))
        run = runner or flowdelta_runner(parsed.binary, parsed.repository)
        measurements = [measure(entry, run, runs, warmup) for entry in budget["ranges"]]
        tightened, changes = ratchet(budget, measurements)
    except PerfGateError as error:
        print(f"perf_gate: {error}", file=sys.stderr)
        return 2

    limits = {entry["name"]: entry["budgets"] for entry in budget["ranges"]}
    for measurement in measurements:
        print(f"{measurement.name}: {measurement.files} files, median of {runs} runs")
        for metric in sorted(measurement.values):
            value = measurement.values[metric]
            print(f"{measurement.name}: {metric} {value:.1f} ms (budget {limits[measurement.name][metric]:g} ms)")

    failures = evaluate(budget, measurements)
    for failure in failures:
        print(f"perf_gate: {failure}", file=sys.stderr)
    if parsed.record_improvements and changes:
        parsed.budget.write_text(json.dumps(tightened, indent=2) + "\n", encoding="utf-8")
        print("Tightened " + "; ".join(changes))
    elif changes:
        print("Could tighten with --record-improvements: " + "; ".join(changes))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
