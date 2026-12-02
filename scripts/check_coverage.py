#!/usr/bin/env python3

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
EXCLUDED_TARGETS = ("FlowDeltaCLI", "FlowDeltaCommandLine", "FlowDeltaReference")
LIBRARY_SOURCE = re.compile(r"Sources/(FlowDelta[^/]*)/")


def parse_arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Enforce and ratchet FlowDelta source coverage from an Xcode result bundle or llvm-cov JSON."
    )
    parser.add_argument("xcresult", type=Path, nargs="?", help="an xcodebuild result bundle, read with xccov")
    parser.add_argument(
        "--llvm-cov-json",
        type=Path,
        help="the llvm-cov export that `swift test --enable-code-coverage` writes to `swift test --show-codecov-path`",
    )
    parser.add_argument(
        "--source-root",
        type=Path,
        default=SCRIPTS.parent,
        help="the package root that llvm-cov file names are relative to (default: this repository)",
    )
    parser.add_argument(
        "--baseline",
        type=Path,
        help="coverage floors (default: coverage-baseline.json for xcresult, coverage-baseline-linux.json for llvm-cov)",
    )
    parser.add_argument("--record-improvements", action="store_true")
    arguments = parser.parse_args()
    if (arguments.xcresult is None) == (arguments.llvm_cov_json is None):
        parser.error("pass either an xcresult bundle or --llvm-cov-json")
    if arguments.baseline is None:
        name = "coverage-baseline.json" if arguments.xcresult is not None else "coverage-baseline-linux.json"
        arguments.baseline = SCRIPTS / name
    return arguments


def load_report(path: Path) -> dict:
    process = subprocess.run(
        ["xcrun", "xccov", "view", "--report", "--json", str(path)],
        check=False,
        capture_output=True,
        text=True,
    )
    if process.returncode:
        raise RuntimeError(process.stderr.strip() or "xccov failed")
    return json.loads(process.stdout)


def source_files(report: dict) -> dict[str, float]:
    result: dict[str, float] = {}
    for target in report.get("targets", []):
        for source in target.get("files", []):
            path = source.get("path", "")
            if "/Sources/FlowDelta" not in path:
                continue
            if any(f"/Sources/{target}/" in path for target in EXCLUDED_TARGETS):
                continue
            result[path] = float(source.get("lineCoverage", 0)) * 100
    return result


def overall_coverage(files: dict[str, float], report: dict) -> float:
    covered = 0
    executable = 0
    by_path = {
        source.get("path", ""): source
        for target in report.get("targets", [])
        for source in target.get("files", [])
    }
    for path in files:
        source = by_path[path]
        executable += int(source.get("executableLines", 0))
        covered += int(source.get("coveredLines", 0))
    return 100 if executable == 0 else covered * 100 / executable


def xcresult_coverage(path: Path) -> tuple[dict[str, float], float]:
    report = load_report(path)
    files = source_files(report)
    return files, overall_coverage(files, report) if files else 0


def library_path(filename: str, root: str) -> str | None:
    """The root-relative path of a library source, or None for tests, CLI, dependencies and build products."""
    relative = os.path.relpath(os.path.realpath(filename), root)
    match = LIBRARY_SOURCE.match(relative)
    if match is None or match.group(1) in EXCLUDED_TARGETS:
        return None
    return relative


def llvm_cov_coverage(path: Path, source_root: Path) -> tuple[dict[str, float], float]:
    """Line coverage per library source and overall, from `llvm-cov export` JSON (`data[0].files[].summary.lines`)."""
    export = json.loads(path.read_text())
    root = os.path.realpath(source_root)
    lines: dict[str, tuple[int, int]] = {}
    for source in export["data"][0]["files"]:
        relative = library_path(source["filename"], root)
        if relative is not None:
            summary = source["summary"]["lines"]
            lines[relative] = (int(summary["count"]), int(summary["covered"]))
    files = {
        relative: 100 if count == 0 else covered * 100 / count for relative, (count, covered) in lines.items()
    }
    executable = sum(count for count, _ in lines.values())
    covered = sum(covered for _, covered in lines.values())
    return files, 100 if executable == 0 else covered * 100 / executable


def main() -> int:
    arguments = parse_arguments()
    if arguments.xcresult is not None:
        files, overall = xcresult_coverage(arguments.xcresult)
    else:
        files, overall = llvm_cov_coverage(arguments.llvm_cov_json, arguments.source_root)
    if not files:
        print("No FlowDelta library sources found in coverage report", file=sys.stderr)
        return 1
    baseline = json.loads(arguments.baseline.read_text())
    failures: list[str] = []
    if round(overall, 2) < float(baseline["overall"]):
        failures.append(f"overall {overall:.2f}% < {baseline['overall']:.2f}%")
    for suffix, floor in baseline.get("files", {}).items():
        matches = [coverage for path, coverage in files.items() if path.endswith(suffix)]
        if not matches:
            failures.append(f"missing baseline file {suffix}")
        elif round(matches[0], 2) < float(floor):
            failures.append(f"{suffix} {matches[0]:.2f}% < {float(floor):.2f}%")
    print(f"FlowDelta library coverage: {overall:.2f}% across {len(files)} files")
    for failure in failures:
        print(f"coverage failure: {failure}", file=sys.stderr)
    if failures:
        return 1
    if arguments.record_improvements:
        baseline["overall"] = round(max(float(baseline["overall"]), overall), 2)
        for suffix, floor in list(baseline.get("files", {}).items()):
            match = next(coverage for path, coverage in files.items() if path.endswith(suffix))
            baseline["files"][suffix] = round(max(float(floor), match), 2)
        arguments.baseline.write_text(json.dumps(baseline, indent=2, sort_keys=True) + "\n")
        print(f"Ratchet recorded in {arguments.baseline}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
