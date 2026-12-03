#!/usr/bin/env python3
"""Unit tests for perf_gate.py with fake timings. Run: python3 -I scripts/test_perf_gate.py"""

from __future__ import annotations

import importlib.util
import io
import json
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

# Loading perf_gate.py must not leave a __pycache__ directory in scripts/.
sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location("perf_gate", Path(__file__).resolve().parent / "perf_gate.py")
assert SPEC is not None and SPEC.loader is not None
perf_gate = importlib.util.module_from_spec(SPEC)
sys.modules["perf_gate"] = perf_gate
SPEC.loader.exec_module(perf_gate)


def budget(per_file: float = 200, first_delta: float = 1000, headroom: float = 2.0, runs: int = 5) -> dict:
    return {
        "headroom": headroom,
        "runs": runs,
        "warmup": 1,
        "ranges": [
            {
                "name": "small",
                "base": "a~1",
                "target": "a",
                "budgets": {"parseAndTriagePerFileMs": per_file, "firstFunctionDeltaMs": first_delta},
            }
        ],
    }


class FakeRunner:
    """Returns queued (timings, file count) results and records each call."""

    def __init__(self, results: list[tuple[dict, int]]):
        self.results = list(results)
        self.calls: list[tuple[str, str]] = []

    def __call__(self, base: str, target: str) -> tuple[dict, int]:
        self.calls.append((base, target))
        return self.results.pop(0)


def timings(parse: float, first: float | None) -> dict:
    result = {"parseAndTriage": parse, "total": parse * 2}
    if first is not None:
        result["firstFunctionDelta"] = first
    return result


class MedianTests(unittest.TestCase):
    def test_median_of_odd_and_even_counts(self):
        self.assertEqual(perf_gate.median([5, 1, 3]), 3)
        self.assertEqual(perf_gate.median([4, 1, 3, 2]), 2.5)
        with self.assertRaises(ValueError):
            perf_gate.median([])


class ParseTimingsTests(unittest.TestCase):
    def test_reads_the_last_json_object_on_standard_error(self):
        text = 'Analyzing 3/14\r\nwarning: something\n{"parseAndTriage":12.5,"firstFunctionDelta":30.0}\n'
        self.assertEqual(perf_gate.parse_timings(text), {"parseAndTriage": 12.5, "firstFunctionDelta": 30.0})

    def test_without_timings_is_an_error(self):
        with self.assertRaises(perf_gate.PerfGateError):
            perf_gate.parse_timings("Error: no such revision\n")


class MeasureTests(unittest.TestCase):
    def test_takes_medians_of_the_measured_runs_after_warming_up(self):
        runner = FakeRunner(
            [(timings(9999, 9999), 10)]
            + [(timings(parse, first), 10) for parse, first in [(100, 50), (300, 70), (200, 60), (900, 90), (150, 40)]]
        )
        measured = perf_gate.measure(budget()["ranges"][0], runner, runs=5, warmup=1)
        self.assertEqual(runner.calls, [("a~1", "a")] * 6)
        self.assertEqual(measured.files, 10)
        self.assertEqual(measured.values["parseAndTriagePerFileMs"], 20.0)
        self.assertEqual(measured.values["firstFunctionDeltaMs"], 60)

    def test_a_range_without_function_deltas_or_files_is_an_error(self):
        with self.assertRaisesRegex(perf_gate.PerfGateError, "firstFunctionDelta"):
            perf_gate.measure(budget()["ranges"][0], FakeRunner([(timings(10, None), 3)]), runs=1, warmup=0)
        with self.assertRaisesRegex(perf_gate.PerfGateError, "no files"):
            perf_gate.measure(budget()["ranges"][0], FakeRunner([(timings(10, 5), 0)]), runs=1, warmup=0)

    def test_file_counts_must_agree_across_runs(self):
        runner = FakeRunner([(timings(10, 5), 3), (timings(10, 5), 4)])
        with self.assertRaisesRegex(perf_gate.PerfGateError, "file counts"):
            perf_gate.measure(budget()["ranges"][0], runner, runs=2, warmup=0)


class EvaluateTests(unittest.TestCase):
    def test_passes_within_budget_and_fails_over_it(self):
        within = perf_gate.Measurement("small", 10, {"parseAndTriagePerFileMs": 199.9, "firstFunctionDeltaMs": 1000})
        self.assertEqual(perf_gate.evaluate(budget(), [within]), [])

        over = perf_gate.Measurement("small", 10, {"parseAndTriagePerFileMs": 200.1, "firstFunctionDeltaMs": 1500})
        failures = perf_gate.evaluate(budget(), [over])
        self.assertEqual(len(failures), 2)
        self.assertIn("small: parseAndTriagePerFileMs 200.1 ms is over its 200 ms budget", failures)
        self.assertIn("small: firstFunctionDeltaMs 1500.0 ms is over its 1000 ms budget", failures)

    def test_a_budget_without_a_measurement_fails(self):
        self.assertEqual(perf_gate.evaluate(budget(), []), ["small: not measured"])


class RatchetTests(unittest.TestCase):
    def test_tightens_to_the_median_times_headroom_rounded_up(self):
        measured = perf_gate.Measurement("small", 10, {"parseAndTriagePerFileMs": 9.2, "firstFunctionDeltaMs": 300.1})
        tightened, changes = perf_gate.ratchet(budget(), [measured])
        self.assertEqual(tightened["ranges"][0]["budgets"], {"parseAndTriagePerFileMs": 19, "firstFunctionDeltaMs": 601})
        self.assertEqual(
            changes,
            [
                "small: firstFunctionDeltaMs 1000 -> 601 ms",
                "small: parseAndTriagePerFileMs 200 -> 19 ms",
            ],
        )
        self.assertEqual(budget()["ranges"][0]["budgets"]["firstFunctionDeltaMs"], 1000, "The input is unchanged")

    def test_never_loosens(self):
        measured = perf_gate.Measurement("small", 10, {"parseAndTriagePerFileMs": 150, "firstFunctionDeltaMs": 2000})
        tightened, changes = perf_gate.ratchet(budget(per_file=200, first_delta=1000), [measured])
        self.assertEqual(tightened["ranges"][0]["budgets"], {"parseAndTriagePerFileMs": 200, "firstFunctionDeltaMs": 1000})
        self.assertEqual(changes, [])

    def test_headroom_below_one_is_refused(self):
        with self.assertRaises(perf_gate.PerfGateError):
            perf_gate.ratchet(budget(headroom=0.9), [])


class MainTests(unittest.TestCase):
    def run_main(self, arguments: list[str], runner: FakeRunner) -> tuple[int, str, str]:
        stdout, stderr = io.StringIO(), io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            status = perf_gate.main(arguments, runner=runner)
        return status, stdout.getvalue(), stderr.getvalue()

    def write_budget(self, directory: str, value: dict) -> Path:
        path = Path(directory) / "perf-budget.json"
        path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")
        return path

    def test_exits_zero_within_budget_and_one_over_it(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.write_budget(directory, budget(runs=1))
            fast = FakeRunner([(timings(50, 100), 10)] * 2)
            status, output, _ = self.run_main(["--budget", str(path)], fast)
            self.assertEqual(status, 0)
            self.assertIn("small: parseAndTriagePerFileMs 5.0 ms (budget 200 ms)", output)
            self.assertEqual(len(fast.calls), 2, "One warm-up run and one measured run")

            slow = FakeRunner([(timings(5000, 2000), 10)] * 2)
            status, _, errors = self.run_main(["--budget", str(path)], slow)
            self.assertEqual(status, 1)
            self.assertIn("over its 1000 ms budget", errors)

    def test_record_improvements_rewrites_only_tighter_budgets(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.write_budget(directory, budget(runs=1))
            runner = FakeRunner([(timings(50, 100), 10)] * 2)
            status, output, _ = self.run_main(["--budget", str(path), "--record-improvements"], runner)
            self.assertEqual(status, 0)
            saved = json.loads(path.read_text(encoding="utf-8"))
            self.assertEqual(saved["ranges"][0]["budgets"], {"parseAndTriagePerFileMs": 10, "firstFunctionDeltaMs": 200})
            self.assertIn("Tightened", output)

    def test_runs_option_overrides_the_budget_and_must_be_positive(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.write_budget(directory, budget(runs=5))
            runner = FakeRunner([(timings(50, 100), 10)] * 4)
            status, _, _ = self.run_main(["--budget", str(path), "--runs", "3"], runner)
            self.assertEqual(status, 0)
            self.assertEqual(len(runner.calls), 4)
            with self.assertRaises(SystemExit):
                self.run_main(["--budget", str(path), "--runs", "0"], FakeRunner([]))

    def test_a_run_error_exits_two(self):
        def failing(base: str, target: str) -> tuple[dict, int]:
            raise perf_gate.PerfGateError(f"flowdelta failed for {base} {target}")

        with tempfile.TemporaryDirectory() as directory:
            path = self.write_budget(directory, budget(runs=1))
            stdout, stderr = io.StringIO(), io.StringIO()
            with redirect_stdout(stdout), redirect_stderr(stderr):
                status = perf_gate.main(["--budget", str(path)], runner=failing)
            self.assertEqual(status, 2)
            self.assertIn("flowdelta failed for a~1 a", stderr.getvalue())


class CheckedInBudgetTests(unittest.TestCase):
    def test_the_checked_in_budget_names_the_plan_ranges_within_the_plan_limits(self):
        value = perf_gate.load_budget(Path(__file__).resolve().parent / "perf-budget.json")
        ranges = {(entry["base"], entry["target"]) for entry in value["ranges"]}
        self.assertEqual(ranges, {("3af3d1d~1", "3af3d1d"), ("c5bb248", "ba43e54")})
        for entry in value["ranges"]:
            self.assertLessEqual(entry["budgets"]["parseAndTriagePerFileMs"], 200)
            self.assertLessEqual(entry["budgets"]["firstFunctionDeltaMs"], 1000)
        self.assertGreaterEqual(value["headroom"], 1)
        self.assertEqual(value["runs"], 5)


if __name__ == "__main__":
    unittest.main()
