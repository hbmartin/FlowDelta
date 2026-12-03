#!/usr/bin/env python3
"""Checks release flowdelta timings against scripts/perf-budget.json, and can tighten that budget.

For each budgeted revision range, runs `flowdelta analyze --timings` once to warm up and then `runs` times (5 by
default), and compares the medians with the range's budgets:

- parseAndTriagePerFileMs: the `parseAndTriage` stage divided by the number of files the report lists;
- firstFunctionDeltaMs: the `firstFunctionDelta` stage, from the start of the analysis to its first function delta;
- firstDeltaAfterTriageMs: `firstFunctionDelta` minus `parseAndTriage` (at least 0), the wait for the first delta
  once every file is triaged.

The first function delta comes only after the last file is triaged, so firstFunctionDeltaMs is about the whole
parse and triage plus firstDeltaAfterTriageMs: about files x parseAndTriagePerFileMs. Its budget has to cover the
range's whole triage on the budget's machine with headroom, so a range with more files needs a larger one. The plan's
budgets are under 200 ms per file and under 1 s to the first delta for a plan-sized change (14 files).

Budgets belong to one machine, the budget's `machine` (a GitHub runner label such as macos-15).
`--record-improvements` is the ratchet: it lowers each budget to its median times the budget's `headroom`, rounded up
to a whole millisecond, never below the metric's `floors` entry, and never raises one. It refuses unless the medians
were measured on that machine: pass `--machine LABEL` when running there, or `--medians FILE` with the medians a run
there saved with `--write-medians`. Loosening a budget is a deliberate edit to the JSON.

`--report-only` reports budgets that are over as warnings and exits 0, for informational runs; `--summary FILE`
appends a Markdown table (such as to $GITHUB_STEP_SUMMARY).

Exit status: 0 within budget (or with --report-only), 1 over budget, 2 when a run fails, the budget or medians are
invalid, or the ratchet is refused.

Usage: scripts/perf_gate.py [--binary .build/release/flowdelta] [--repository .] [--budget scripts/perf-budget.json]
                            [--runs N] [--warmup N] [--machine LABEL] [--medians FILE | --write-medians FILE]
                            [--report-only] [--summary FILE] [--record-improvements]
"""

from __future__ import annotations

import argparse
import copy
import json
import math
import os
import statistics
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

SCRIPTS = Path(__file__).resolve().parent
METRICS = ("firstDeltaAfterTriageMs", "firstFunctionDeltaMs", "parseAndTriagePerFileMs")
# The lowest limit the ratchet records, so a median of 0 ms without a floor still leaves a positive budget.
MINIMUM_LIMIT_MS = 1

# Runs one analysis of a range and returns its `--timings` object and the number of files its report lists.
Runner = Callable[[str, str], "tuple[dict, int]"]


class PerfGateError(Exception):
    """A run failed, the budget or medians are invalid, or the ratchet was refused."""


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
    after_triage: list[float] = []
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
        after_triage.append(max(0.0, timings["firstFunctionDelta"] - timings["parseAndTriage"]))
    if len(file_counts) > 1:
        raise PerfGateError(f"{name}: file counts differ between runs: {sorted(file_counts)}")
    return Measurement(
        name,
        file_counts.pop(),
        {
            "firstDeltaAfterTriageMs": median(after_triage),
            "firstFunctionDeltaMs": median(first_delta),
            "parseAndTriagePerFileMs": median(per_file),
        },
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
    """A copy of `budget` with each limit lowered to its median times `headroom`, rounded up and at least the
    metric's floor and `MINIMUM_LIMIT_MS`, where that is lower, and a line per change. Limits never rise, and stay
    positive, as `load_budget` requires, without a floor too."""
    headroom = budget.get("headroom", 2.0)
    if not isinstance(headroom, (int, float)) or headroom < 1:
        raise PerfGateError(f"headroom must be a number of at least 1, not {headroom!r}")
    floors = budget.get("floors", {})
    tightened = copy.deepcopy(budget)
    by_name = {measurement.name: measurement for measurement in measurements}
    changes: list[str] = []
    for entry in tightened["ranges"]:
        measurement = by_name.get(entry["name"])
        if measurement is None:
            continue
        for metric in sorted(entry["budgets"]):
            limit = entry["budgets"][metric]
            proposed = max(
                math.ceil(measurement.values[metric] * headroom),
                math.ceil(floors.get(metric, 0)),
                MINIMUM_LIMIT_MS,
            )
            if proposed < limit:
                entry["budgets"][metric] = proposed
                changes.append(f"{entry['name']}: {metric} {limit:g} -> {proposed} ms")
    return tightened, changes


def count(value: object, name: str, minimum: int) -> int:
    """`value` as a count of at least `minimum`: an integer, not a bool, a float or a string."""
    if isinstance(value, bool) or not isinstance(value, int) or value < minimum:
        raise PerfGateError(f"{name} must be a whole number of at least {minimum}, not {value!r}")
    return value


def check_ranges(budget: dict, measurements: list[Measurement], source: Path) -> None:
    """Refuses medians from `source` unless they name exactly the budget's ranges."""
    budgeted = {entry["name"] for entry in budget["ranges"]}
    measured = {measurement.name for measurement in measurements}
    if measured != budgeted:
        unknown = ", ".join(sorted(measured - budgeted)) or "none"
        missing = ", ".join(sorted(budgeted - measured)) or "none"
        raise PerfGateError(
            f"the medians {source} do not match the budget's ranges: not budgeted: {unknown}; not measured: {missing}"
        )


def load_budget(path: Path) -> dict:
    try:
        budget = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise PerfGateError(f"cannot read the budget {path}: {error}") from error
    if not isinstance(budget, dict) or not isinstance(budget.get("machine"), str) or not budget["machine"]:
        raise PerfGateError(f"{path} must name the machine its budgets are for, as machine (e.g. macos-15)")
    floors = budget.get("floors", {})
    if not isinstance(floors, dict) or not all(
        metric in METRICS and isinstance(value, (int, float)) and value >= 0 for metric, value in floors.items()
    ):
        raise PerfGateError(f"{path}: floors must map metrics to numbers of at least 0")
    count(budget.get("runs", 5), f"{path}: runs", 1)
    count(budget.get("warmup", 1), f"{path}: warmup", 0)
    ranges = budget.get("ranges")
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


def write_medians(path: Path, machine: str | None, runs: int, measurements: list[Measurement]) -> None:
    value = {
        "machine": machine,
        "runs": runs,
        "ranges": {m.name: {"files": m.files, **m.values} for m in measurements},
    }
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def load_medians(path: Path) -> tuple[str | None, int, list[Measurement]]:
    """The machine, run count and measurements a `--write-medians` file holds."""
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
        ranges = value["ranges"]
        measurements = [
            Measurement(name, int(entry["files"]), {metric: float(entry[metric]) for metric in METRICS})
            for name, entry in sorted(ranges.items())
        ]
        runs = value["runs"]
    except (OSError, json.JSONDecodeError, KeyError, TypeError, ValueError, AttributeError) as error:
        raise PerfGateError(f"cannot read the medians {path}: {error}") from error
    return value.get("machine"), count(runs, f"{path}: runs", 1), measurements


def markdown_summary(
    budget: dict, measurements: list[Measurement], runs: int, machine: str | None, failures: list[str]
) -> str:
    limits = {entry["name"]: entry["budgets"] for entry in budget["ranges"]}
    lines = [
        "### FlowDelta performance",
        "",
        f"{machine or 'unnamed machine'}, median of {runs} runs; budgets are for {budget['machine']}.",
        "",
        "| Range | Files | Metric | Median | Budget | |",
        "|---|---|---|---|---|---|",
    ]
    for measurement in measurements:
        for metric in METRICS:
            value, limit = measurement.values[metric], limits[measurement.name][metric]
            status = "over" if value > limit else "ok"
            lines.append(
                f"| {measurement.name} | {measurement.files} | {metric} | {value:.1f} ms | {limit:g} ms | {status} |"
            )
    lines.append("")
    if failures:
        lines += [f"- {failure}" for failure in failures] + [""]
    return "\n".join(lines) + "\n"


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
        "--machine",
        default=os.environ.get("FLOWDELTA_PERF_MACHINE") or None,
        help="the machine this runs on, such as the runner label (default: $FLOWDELTA_PERF_MACHINE)",
    )
    sources = parser.add_mutually_exclusive_group()
    sources.add_argument("--medians", type=Path, help="use the medians a --write-medians run saved; measure nothing")
    sources.add_argument("--write-medians", type=Path, help="save the medians and the machine to this file")
    parser.add_argument("--report-only", action="store_true", help="warn about budgets that are over; exit 0")
    parser.add_argument("--summary", type=Path, help="append a Markdown table to this file")
    parser.add_argument(
        "--record-improvements",
        action="store_true",
        help="lower each budget to its median times the headroom where that is tighter; never raise one; only "
        "with medians from the budget's machine",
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
        if parsed.medians is not None:
            machine, runs, measurements = load_medians(parsed.medians)
            check_ranges(budget, measurements, parsed.medians)
        else:
            machine = parsed.machine
            runs = parsed.runs if parsed.runs is not None else budget.get("runs", 5)
            warmup = parsed.warmup if parsed.warmup is not None else budget.get("warmup", 1)
            run = runner or flowdelta_runner(parsed.binary, parsed.repository)
            measurements = [measure(entry, run, runs, warmup) for entry in budget["ranges"]]
        if parsed.write_medians is not None:
            write_medians(parsed.write_medians, machine, runs, measurements)
        tightened, changes = ratchet(budget, measurements)
        if parsed.record_improvements and machine != budget["machine"]:
            raise PerfGateError(
                f"refusing to tighten budgets for {budget['machine']} with medians from "
                f"{machine or 'an unnamed machine'}: run on {budget['machine']} with --machine {budget['machine']}, "
                "or pass --medians from a run there"
            )
    except PerfGateError as error:
        print(f"perf_gate: {error}", file=sys.stderr)
        return 2

    limits = {entry["name"]: entry["budgets"] for entry in budget["ranges"]}
    print(f"{machine or 'unnamed machine'}; budgets for {budget['machine']}")
    for measurement in measurements:
        print(f"{measurement.name}: {measurement.files} files, median of {runs} runs")
        for metric in METRICS:
            value = measurement.values[metric]
            print(f"{measurement.name}: {metric} {value:.1f} ms (budget {limits[measurement.name][metric]:g} ms)")

    failures = evaluate(budget, measurements)
    for failure in failures:
        print(f"perf_gate: {'warning: ' if parsed.report_only else ''}{failure}", file=sys.stderr)
    if parsed.summary is not None:
        text = markdown_summary(budget, measurements, runs, machine, failures)
        if parsed.report_only:
            text += "Report only: budgets over their limit do not fail this job; the release workflow enforces them.\n"
        with parsed.summary.open("a", encoding="utf-8") as handle:
            handle.write(text)
    if parsed.record_improvements and changes:
        parsed.budget.write_text(json.dumps(tightened, indent=2) + "\n", encoding="utf-8")
        print("Tightened " + "; ".join(changes))
    elif changes:
        print("Could tighten with --record-improvements on " + budget["machine"] + ": " + "; ".join(changes))
    return 1 if failures and not parsed.report_only else 0


if __name__ == "__main__":
    sys.exit(main())
