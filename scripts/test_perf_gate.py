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

MACHINE = "macos-15"


def budget(
    per_file: float = 200,
    first_delta: float = 1000,
    after_triage: float = 250,
    headroom: float = 2.0,
    runs: int = 5,
    floors: dict | None = None,
) -> dict:
    value = {
        "machine": MACHINE,
        "headroom": headroom,
        "runs": runs,
        "warmup": 1,
        "ranges": [
            {
                "name": "small",
                "base": "a~1",
                "target": "a",
                "budgets": {
                    "firstDeltaAfterTriageMs": after_triage,
                    "firstFunctionDeltaMs": first_delta,
                    "parseAndTriagePerFileMs": per_file,
                },
            }
        ],
    }
    if floors is not None:
        value["floors"] = floors
    return value


def values(per_file: float, first_delta: float, after_triage: float) -> dict:
    return {
        "firstDeltaAfterTriageMs": after_triage,
        "firstFunctionDeltaMs": first_delta,
        "parseAndTriagePerFileMs": per_file,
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
            + [
                (timings(parse, first), 10)
                for parse, first in [(100, 102), (300, 330), (200, 205), (900, 901), (150, 140)]
            ]
        )
        measured = perf_gate.measure(budget()["ranges"][0], runner, runs=5, warmup=1)
        self.assertEqual(runner.calls, [("a~1", "a")] * 6)
        self.assertEqual(measured.files, 10)
        self.assertEqual(measured.values["parseAndTriagePerFileMs"], 20.0)
        self.assertEqual(measured.values["firstFunctionDeltaMs"], 205)
        # The time from the last triaged file to the first delta: 2, 30, 5, 1 and 0 (never negative).
        self.assertEqual(measured.values["firstDeltaAfterTriageMs"], 2)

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
        within = perf_gate.Measurement("small", 10, values(199.9, 1000, 250))
        self.assertEqual(perf_gate.evaluate(budget(), [within]), [])

        over = perf_gate.Measurement("small", 10, values(200.1, 1500, 300))
        failures = perf_gate.evaluate(budget(), [over])
        self.assertEqual(
            failures,
            [
                "small: firstDeltaAfterTriageMs 300.0 ms is over its 250 ms budget",
                "small: firstFunctionDeltaMs 1500.0 ms is over its 1000 ms budget",
                "small: parseAndTriagePerFileMs 200.1 ms is over its 200 ms budget",
            ],
        )

    def test_a_budget_without_a_measurement_fails(self):
        self.assertEqual(perf_gate.evaluate(budget(), []), ["small: not measured"])


class RatchetTests(unittest.TestCase):
    def test_tightens_to_the_median_times_headroom_rounded_up(self):
        measured = perf_gate.Measurement("small", 10, values(9.2, 300.1, 40.2))
        tightened, changes = perf_gate.ratchet(budget(), [measured])
        self.assertEqual(tightened["ranges"][0]["budgets"], values(19, 601, 81))
        self.assertEqual(
            changes,
            [
                "small: firstDeltaAfterTriageMs 250 -> 81 ms",
                "small: firstFunctionDeltaMs 1000 -> 601 ms",
                "small: parseAndTriagePerFileMs 200 -> 19 ms",
            ],
        )
        self.assertEqual(budget()["ranges"][0]["budgets"]["firstFunctionDeltaMs"], 1000, "The input is unchanged")

    def test_never_loosens(self):
        measured = perf_gate.Measurement("small", 10, values(150, 2000, 400))
        tightened, changes = perf_gate.ratchet(budget(), [measured])
        self.assertEqual(tightened["ranges"][0]["budgets"], values(200, 1000, 250))
        self.assertEqual(changes, [])

    def test_never_tightens_below_a_floor(self):
        floors = {"firstDeltaAfterTriageMs": 50, "parseAndTriagePerFileMs": 20}
        measured = perf_gate.Measurement("small", 10, values(2, 300.1, 1.5))
        tightened, changes = perf_gate.ratchet(budget(floors=floors), [measured])
        self.assertEqual(tightened["ranges"][0]["budgets"], values(20, 601, 50))
        self.assertIn("small: firstDeltaAfterTriageMs 250 -> 50 ms", changes)
        at_floor = budget(after_triage=50, per_file=20, floors=floors)
        self.assertEqual(perf_gate.ratchet(at_floor, [measured])[1], ["small: firstFunctionDeltaMs 1000 -> 601 ms"])

    def test_a_limit_stays_at_least_one_millisecond_without_a_floor(self):
        measured = perf_gate.Measurement("small", 10, values(0.0, 0.0, 0.0))
        tightened, changes = perf_gate.ratchet(budget(), [measured])
        self.assertEqual(tightened["ranges"][0]["budgets"], values(1, 1, 1))
        self.assertIn("small: firstDeltaAfterTriageMs 250 -> 1 ms", changes)
        self.assertEqual(perf_gate.ratchet(budget(per_file=1, first_delta=1, after_triage=1), [measured])[1], [])
        floors = {"firstDeltaAfterTriageMs": 0}
        self.assertEqual(perf_gate.ratchet(budget(floors=floors), [measured])[0]["ranges"][0]["budgets"], values(1, 1, 1))

    def test_headroom_below_one_is_refused(self):
        with self.assertRaises(perf_gate.PerfGateError):
            perf_gate.ratchet(budget(headroom=0.9), [])


class SummaryTests(unittest.TestCase):
    def test_markdown_lists_every_metric_against_its_budget(self):
        measured = perf_gate.Measurement("small", 10, values(200.1, 900, 2.5))
        text = perf_gate.markdown_summary(budget(), [measured], runs=5, machine=MACHINE, failures=["x"])
        self.assertIn("### FlowDelta performance", text)
        self.assertIn("macos-15, median of 5 runs", text)
        self.assertIn("| small | 10 | parseAndTriagePerFileMs | 200.1 ms | 200 ms | over |", text)
        self.assertIn("| small | 10 | firstFunctionDeltaMs | 900.0 ms | 1000 ms | ok |", text)
        self.assertIn("| small | 10 | firstDeltaAfterTriageMs | 2.5 ms | 250 ms | ok |", text)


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

    def test_report_only_never_fails_over_budget_and_writes_the_summary(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.write_budget(directory, budget(runs=1))
            summary = Path(directory) / "summary.md"
            summary.write_text("earlier\n", encoding="utf-8")
            slow = FakeRunner([(timings(5000, 2000), 10)] * 2)
            status, _, errors = self.run_main(
                ["--budget", str(path), "--report-only", "--summary", str(summary), "--machine", MACHINE], slow
            )
            self.assertEqual(status, 0)
            self.assertIn("warning: small: firstFunctionDeltaMs 2000.0 ms is over its 1000 ms budget", errors)
            text = summary.read_text(encoding="utf-8")
            self.assertTrue(text.startswith("earlier\n"), "The summary is appended to")
            self.assertIn("| small | 10 | firstFunctionDeltaMs | 2000.0 ms | 1000 ms | over |", text)
            self.assertIn("Report only", text)

    def test_record_improvements_needs_the_budgets_machine(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.write_budget(directory, budget(runs=1))
            for arguments in [[], ["--machine", "my-laptop"]]:
                runner = FakeRunner([(timings(50, 100), 10)] * 2)
                status, _, errors = self.run_main(["--budget", str(path), "--record-improvements"] + arguments, runner)
                self.assertEqual(status, 2, arguments)
                self.assertIn("refusing to tighten", errors)
                self.assertIn("macos-15", errors)
                self.assertEqual(json.loads(path.read_text(encoding="utf-8")), budget(runs=1), "Unchanged")

            runner = FakeRunner([(timings(50, 100), 10)] * 2)
            status, output, _ = self.run_main(
                ["--budget", str(path), "--record-improvements", "--machine", MACHINE], runner
            )
            self.assertEqual(status, 0)
            saved = json.loads(path.read_text(encoding="utf-8"))
            self.assertEqual(saved["ranges"][0]["budgets"], values(10, 200, 100))
            self.assertEqual(saved["machine"], MACHINE)
            self.assertIn("Tightened", output)

    def test_medians_written_on_one_run_feed_the_ratchet_of_another(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.write_budget(directory, budget(runs=1))
            medians = Path(directory) / "perf-medians.json"
            runner = FakeRunner([(timings(50, 100), 10)] * 2)
            status, _, _ = self.run_main(
                ["--budget", str(path), "--machine", MACHINE, "--write-medians", str(medians)], runner
            )
            self.assertEqual(status, 0)
            written = json.loads(medians.read_text(encoding="utf-8"))
            self.assertEqual(written["machine"], MACHINE)
            self.assertEqual(written["runs"], 1)
            self.assertEqual(written["ranges"]["small"], {"files": 10, **values(5, 100, 50)})

            unused = FakeRunner([])
            status, output, _ = self.run_main(
                ["--budget", str(path), "--medians", str(medians), "--record-improvements"], unused
            )
            self.assertEqual(status, 0)
            self.assertEqual(unused.calls, [], "Recorded medians are not measured again")
            self.assertEqual(json.loads(path.read_text(encoding="utf-8"))["ranges"][0]["budgets"], values(10, 200, 100))
            self.assertIn("Tightened", output)

            written["machine"] = "ubuntu-24.04"
            medians.write_text(json.dumps(written), encoding="utf-8")
            status, _, errors = self.run_main(
                ["--budget", str(path), "--medians", str(medians), "--record-improvements"], FakeRunner([])
            )
            self.assertEqual(status, 2)
            self.assertIn("refusing to tighten", errors)

    def test_runs_option_overrides_the_budget_and_must_be_positive(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.write_budget(directory, budget(runs=5))
            runner = FakeRunner([(timings(50, 100), 10)] * 4)
            status, _, _ = self.run_main(["--budget", str(path), "--runs", "3"], runner)
            self.assertEqual(status, 0)
            self.assertEqual(len(runner.calls), 4)
            with self.assertRaises(SystemExit):
                self.run_main(["--budget", str(path), "--runs", "0"], FakeRunner([]))

    def test_medians_must_name_exactly_the_budgeted_ranges(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.write_budget(directory, budget(runs=1))
            medians = Path(directory) / "perf-medians.json"
            measured = {"files": 10, **values(5, 100, 50)}
            for ranges, message in [
                ({"small": measured, "other": measured}, "other"),
                ({"renamed": measured}, "renamed"),
                ({}, "small"),
            ]:
                medians.write_text(json.dumps({"machine": MACHINE, "runs": 1, "ranges": ranges}), encoding="utf-8")
                for extra in [[], ["--record-improvements"], ["--summary", str(Path(directory) / "summary.md")]]:
                    status, _, errors = self.run_main(
                        ["--budget", str(path), "--medians", str(medians)] + extra, FakeRunner([])
                    )
                    self.assertEqual(status, 2, f"{ranges} {extra}")
                    self.assertIn("perf_gate: ", errors)
                    self.assertIn(message, errors)
                    self.assertNotIn("Traceback", errors)

    def test_runs_and_warmup_must_be_counts(self):
        with tempfile.TemporaryDirectory() as directory:
            for key, bad in [
                ("runs", 0),
                ("runs", -1),
                ("runs", 2.5),
                ("runs", True),
                ("runs", "5"),
                ("runs", None),
                ("warmup", -1),
                ("warmup", 0.5),
                ("warmup", False),
                ("warmup", "1"),
            ]:
                value = budget(runs=1)
                value[key] = bad
                path = self.write_budget(directory, value)
                status, _, errors = self.run_main(["--budget", str(path)], FakeRunner([(timings(50, 100), 10)] * 2))
                self.assertEqual(status, 2, f"{key}={bad!r}")
                self.assertIn(key, errors)
                self.assertNotIn("Traceback", errors)
            value = budget(runs=1)
            value["warmup"] = 0
            path = self.write_budget(directory, value)
            runner = FakeRunner([(timings(50, 100), 10)])
            status, _, _ = self.run_main(["--budget", str(path)], runner)
            self.assertEqual(status, 0)
            self.assertEqual(len(runner.calls), 1, "No warm-up run")

            path = self.write_budget(directory, budget(runs=1))
            medians = Path(directory) / "perf-medians.json"
            for bad in [0, -3, 1.5, True, "1", None]:
                ranges = {"small": {"files": 10, **values(5, 100, 50)}}
                medians.write_text(json.dumps({"machine": MACHINE, "runs": bad, "ranges": ranges}), encoding="utf-8")
                status, _, errors = self.run_main(["--budget", str(path), "--medians", str(medians)], FakeRunner([]))
                self.assertEqual(status, 2, repr(bad))
                self.assertIn("runs", errors)
                self.assertNotIn("Traceback", errors)

    def test_a_run_error_exits_two(self):
        def failing(base: str, target: str) -> tuple[dict, int]:
            raise perf_gate.PerfGateError(f"flowdelta failed for {base} {target}")

        with tempfile.TemporaryDirectory() as directory:
            path = self.write_budget(directory, budget(runs=1))
            stdout, stderr = io.StringIO(), io.StringIO()
            with redirect_stdout(stdout), redirect_stderr(stderr):
                status = perf_gate.main(["--budget", str(path), "--report-only"], runner=failing)
            self.assertEqual(status, 2, "Report-only still fails when flowdelta does")
            self.assertIn("flowdelta failed for a~1 a", stderr.getvalue())

    def test_a_budget_without_a_machine_is_invalid(self):
        with tempfile.TemporaryDirectory() as directory:
            value = budget(runs=1)
            del value["machine"]
            path = self.write_budget(directory, value)
            status, _, errors = self.run_main(["--budget", str(path)], FakeRunner([]))
            self.assertEqual(status, 2)
            self.assertIn("machine", errors)


class CheckedInBudgetTests(unittest.TestCase):
    def test_the_checked_in_budget_names_the_plan_ranges_within_the_plan_limits(self):
        value = perf_gate.load_budget(Path(__file__).resolve().parent / "perf-budget.json")
        self.assertEqual(value["machine"], MACHINE)
        budgets = {(entry["base"], entry["target"]): entry["budgets"] for entry in value["ranges"]}
        self.assertEqual(set(budgets), {("3af3d1d~1", "3af3d1d"), ("c5bb248", "ba43e54")})
        for limits in budgets.values():
            self.assertLessEqual(limits["parseAndTriagePerFileMs"], 200)
            self.assertLessEqual(limits["firstDeltaAfterTriageMs"], 250)
        # The plan's 1 s to the first delta, on the plan-sized range (14 files). The first delta follows triage of
        # every file, so the 46-file range's budget covers triaging 46 files on a 3-vCPU runner with headroom.
        self.assertLessEqual(budgets[("3af3d1d~1", "3af3d1d")]["firstFunctionDeltaMs"], 1000)
        self.assertLessEqual(budgets[("c5bb248", "ba43e54")]["firstFunctionDeltaMs"], 2000)
        self.assertGreaterEqual(value["headroom"], 1)
        self.assertEqual(value["runs"], 5)


if __name__ == "__main__":
    unittest.main()
