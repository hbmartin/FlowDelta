"""The M4 CLI smoke matrix: runs the release flowdelta over real history and scratch repositories, checks each
run's exit status and every output, and prints a Markdown table of results.

Usage: python3 -I smoke.py <flowdelta binary> <repository> <scratch directory (from scratch.sh)> <output directory>
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from pathlib import Path

sys.dont_write_bytecode = True  # keep __pycache__ out of notes/artifacts
sys.path.insert(0, str(Path(__file__).resolve().parent))
import checks  # noqa: E402

if len(sys.argv) != 5:
    sys.exit(__doc__.strip().splitlines()[-1])
FD, REPO, SCRATCH, OUT = (Path(argument).resolve() for argument in sys.argv[1:5])
# A reused output directory could hold an earlier run's files, which later checks would then read.
if OUT.exists() and (not OUT.is_dir() or any(OUT.iterdir())):
    sys.exit(f"{OUT} already exists and is not an empty directory. Remove it, or choose another output directory.")
OUT.mkdir(parents=True, exist_ok=True)
R1 = ("c7a44c1~1", "c7a44c1")
R2 = ("3af3d1d~1", "3af3d1d")
R3 = ("10b891a~1", "10b891a")  # Python: scripts/perf_gate.py and its tests
R4 = ("2b56e7e^1", "2b56e7e")  # every language: the minimality fixtures
RANGES = {"c7a44c1": R1, "3af3d1d": R2, "10b891a-py": R3}
results: list[dict] = []
ENV = {key: value for key, value in os.environ.items() if key not in ("NO_COLOR", "COLUMNS")}


def git(*arguments: str, cwd: Path = REPO) -> str:
    return subprocess.run(["git", *arguments], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


def run(case: str, argv: list[str], expect: int, *, cwd: Path = REPO, env: dict | None = None,
        outputs: list[tuple[Path, str]] = (), stdout_check: str | None = None,
        asserts: list[tuple[str, bool | callable]] = ()) -> subprocess.CompletedProcess:
    process = subprocess.run([str(FD), *argv], cwd=cwd, capture_output=True, env=env or ENV)
    stdout = process.stdout.decode("utf-8", "replace")
    stderr = process.stderr.decode("utf-8", "replace")
    problems: list[str] = []
    if process.returncode != expect:
        problems.append(f"exit {process.returncode}, expected {expect}: {stderr.strip()[:300]}")
    notes: list[str] = []
    if stdout_check:
        try:
            problems += checks.CHECKS[stdout_check](stdout)
            if stdout_check == "sarif":
                notes.append(checks.sarif_stats(stdout))
        except Exception as error:  # noqa: BLE001
            problems.append(f"stdout {stdout_check}: {error}")
    for path, check in outputs:
        try:
            text = path.read_text(encoding="utf-8")
            problems += [f"{path.name}: {problem}" for problem in checks.CHECKS[check](text)]
            if check == "sarif":
                notes.append(f"{path.name}: {checks.sarif_stats(text)}")
        except Exception as error:  # noqa: BLE001
            problems.append(f"{path.name} {check}: {error}")
    for label, predicate in asserts:
        try:
            value = predicate(stdout, stderr) if callable(predicate) else predicate
        except Exception as error:  # noqa: BLE001
            value = False
            label = f"{label} ({error})"
        if not value:
            problems.append(f"assert failed: {label}")
    results.append({
        "case": case,
        "argv": " ".join(argv),
        "cwd": os.path.relpath(cwd, REPO) if cwd != REPO else ".",
        "exit": process.returncode,
        "expect": expect,
        "ok": not problems,
        "problems": problems,
        "notes": notes,
        "stdout_bytes": len(process.stdout),
    })
    process.stdout_text = stdout  # type: ignore[attr-defined]
    process.stderr_text = stderr  # type: ignore[attr-defined]
    return process


def out(name: str) -> Path:
    return OUT / name


def lines_without_color(text: str) -> list[str]:
    return re.sub(r"\x1b\[[0-9;]*m", "", text).splitlines()


# --- Revisions -----------------------------------------------------------------------------------------------------
default = run("rev: default (c7a44c1)", [*R1], 0, asserts=[
    ("no UNCHANGED rows", lambda o, e: "UNCHANGED" not in o),
    ("lowerSwitch 0/1/2/1", lambda o, e: "lowerSwitch" in o and "0 added, 1 removed, 2 modified, 1 affected" in o),
])
run("rev: --show-unchanged", ["--show-unchanged", *R1], 0, asserts=[
    ("UNCHANGED rows listed", lambda o, e: "UNCHANGED" in o)])
run("rev: A..B", ["c7a44c1~1..c7a44c1"], 0, asserts=[
    ("same as two arguments", lambda o, e: o == default.stdout_text)])
left_tip, right_tip = git("rev-parse", "9c44ea2^2"), git("rev-parse", "6ce748b^2")
merge_base = git("merge-base", left_tip, right_tip)
two_arg = subprocess.run([str(FD), merge_base, right_tip], cwd=REPO, capture_output=True, text=True, env=ENV)
run("rev: A...B (A1 tip...A2 tip)", [f"{left_tip[:9]}...{right_tip[:9]}"], 0, asserts=[
    ("same as merge-base..B", lambda o, e: o == two_arg.stdout and two_arg.returncode == 0),
    ("differs from A..B", lambda o, e: o != subprocess.run([str(FD), f"{left_tip}..{right_tip}"], cwd=REPO,
                                                         capture_output=True, text=True, env=ENV).stdout)])
stage = SCRATCH / "clone-stage"
run("rev: --staged (scratch clone)", ["--staged"], 0, cwd=stage, asserts=[
    ("smokeLabel ADDED", lambda o, e: re.search(r"ADDED\s+FlowDeltaVersion\.smokeLabel", o)),
    ("untracked file absent", lambda o, e: "SmokeUntracked" not in o)])
run("rev: --unstaged (scratch clone)", ["--unstaged"], 0, cwd=stage, asserts=[
    ("smokeLabel MODIFIED", lambda o, e: re.search(r"MODIFIED\s+FlowDeltaVersion\.smokeLabel", o))])
run("rev: --worktree (scratch clone)", ["--worktree"], 0, cwd=stage, asserts=[
    ("smokeLabel ADDED", lambda o, e: re.search(r"ADDED\s+FlowDeltaVersion\.smokeLabel", o)),
    ("untracked file included", lambda o, e: "SmokeUntracked.double" in o)])
run("rev: --worktree json", ["--worktree", "--format", "json", "-o", str(out("worktree.json"))], 0, cwd=stage,
    outputs=[(out("worktree.json"), "json")])
run("rev: --staged sarif", ["--staged", "--format", "sarif"], 0, cwd=stage, stdout_check="sarif")
run("rev: invalid revision", ["no-such-revision", "HEAD"], 1)
run("rev: Python history (10b891a)", [*R3], 0, asserts=[
    ("perf_gate entities", lambda o, e: "Sources" not in o and "perf_gate.py" in o)])
run("rev: all languages (2b56e7e, summary JSON)", ["--format", "json", "--json-detail", "summary", "-o",
                                                    str(out("multilang-summary.json")), *R4], 0,
    outputs=[(out("multilang-summary.json"), "json")],
    asserts=[("five languages", lambda o, e: {f.get("language") for f in json.loads(
        out("multilang-summary.json").read_text())["files"]} >= {"swift", "python", "typescript", "javascript", "go"})])

# --- Formats on real history ---------------------------------------------------------------------------------------
for name, revisions in RANGES.items():
    run(f"fmt {name}: table", [*revisions], 0)
    run(f"fmt {name}: mermaid", ["--format", "mermaid", *revisions], 0,
        asserts=[("flowchart", lambda o, e: o.startswith("flowchart"))])
    run(f"fmt {name}: mermaid changed scope", ["--format", "mermaid", "--mermaid-scope", "changed", *revisions], 0)
    run(f"fmt {name}: markdown", ["--format", "markdown", *revisions], 0)
    run(f"fmt {name}: json summary", ["--format", "json", "--json-detail", "summary", "-o",
                                      str(out(f"{name}-summary.json")), *revisions], 0,
        outputs=[(out(f"{name}-summary.json"), "json")])
    run(f"fmt {name}: sarif", ["--format", "sarif", "-o", str(out(f"{name}.sarif")), *revisions], 0,
        outputs=[(out(f"{name}.sarif"), "sarif")])
    for scope in ("changed", "impact", "functions"):
        run(f"fmt {name}: ranges {scope}", ["--format", "ranges", "--range-scope", scope, "-o",
                                            str(out(f"{name}-{scope}.ranges.json")), *revisions], 0,
            outputs=[(out(f"{name}-{scope}.ranges.json"), "ranges")])
    run(f"fmt {name}: codeql-ranges", ["--format", "codeql-ranges", "-o", str(out(f"{name}.codeql.yml")),
                                       *revisions], 0, outputs=[(out(f"{name}.codeql.yml"), "codeql")])
    run(f"fmt {name}: pr-comment", ["--format", "pr-comment", "-o", str(out(f"{name}.pr.md")), *revisions], 0,
        outputs=[(out(f"{name}.pr.md"), "pr-comment")])
    emit_dir = OUT / f"emit-{name}"
    emit_dir.mkdir(exist_ok=True)
    emits = {"json": "summary.json", "sarif": "log.sarif", "ranges": "ranges.json", "codeql-ranges": "codeql.yml",
             "pr-comment": "pr.md", "markdown": "report.md", "mermaid": "graph.mmd"}
    argv = ["--json-detail", "summary"]
    for fmt, file in emits.items():
        argv += ["--emit", f"{fmt}={emit_dir / file}"]
    run(f"fmt {name}: one run, seven --emit", [*argv, *revisions], 0, outputs=[
        (emit_dir / "summary.json", "json"), (emit_dir / "log.sarif", "sarif"), (emit_dir / "ranges.json", "ranges"),
        (emit_dir / "codeql.yml", "codeql"), (emit_dir / "pr.md", "pr-comment")], asserts=[
        ("emitted sarif == --format sarif", lambda o, e, n=name, d=emit_dir:
            (d / "log.sarif").read_bytes() == out(f"{n}.sarif").read_bytes()),
        ("emitted summary == --format json summary", lambda o, e, n=name, d=emit_dir:
            (d / "summary.json").read_bytes() == out(f"{n}-summary.json").read_bytes()),
        ("emitted ranges == impact ranges", lambda o, e, n=name, d=emit_dir:
            (d / "ranges.json").read_bytes() == out(f"{n}-impact.ranges.json").read_bytes()),
        ("emitted pr-comment == --format pr-comment", lambda o, e, n=name, d=emit_dir:
            (d / "pr.md").read_bytes() == out(f"{n}.pr.md").read_bytes()),
    ])
    direct = subprocess.run([str(FD), *revisions], cwd=REPO, capture_output=True, text=True, env=ENV).stdout
    run(f"fmt {name}: --report summary → table", ["--report", str(out(f"{name}-summary.json"))], 0,
        asserts=[("same table as the analysis", lambda o, e, d=direct: o == d)])

run("fmt c7a44c1: json full", ["--format", "json", "-o", str(out("c7a44c1-full.json")), *R1], 0,
    outputs=[(out("c7a44c1-full.json"), "json")])
run("fmt 10b891a-py: json full", ["--format", "json", "-o", str(out("py-full.json")), *R3], 0,
    outputs=[(out("py-full.json"), "json")])
run("fmt c7a44c1: --report full → table", ["--report", str(out("c7a44c1-full.json"))], 0,
    asserts=[("same table as the analysis", lambda o, e: o == default.stdout_text)])
run("fmt c7a44c1: --report full → codeql-ranges without --ranges-root", [
    "--report", str(out("c7a44c1-full.json")), "--format", "codeql-ranges"], 64)
run("fmt c7a44c1: --report full → codeql-ranges with --ranges-root", [
    "--report", str(out("c7a44c1-full.json")), "--format", "codeql-ranges", "--ranges-root", "/src/flowdelta"], 0,
    stdout_check="codeql")
run("fmt c7a44c1: --report summary with --walkthrough is refused", [
    "--report", str(out("c7a44c1-summary.json")), "--walkthrough"], 1,
    asserts=[("names --json-detail full", lambda o, e: "json-detail full" in e)])
run("fmt c7a44c1: --report summary with --format ranges is refused", [
    "--report", str(out("c7a44c1-summary.json")), "--format", "ranges"], 1,
    asserts=[("names --json-detail full", lambda o, e: "json-detail full" in e)])
run("fmt c7a44c1: --report summary --fail-on affected", [
    "--report", str(out("c7a44c1-summary.json")), "--fail-on", "affected"], 2)
run("fmt c7a44c1: paths subcommand from summary is refused", [
    "paths", "--report", str(out("c7a44c1-summary.json"))], 1)

# --- Review options ------------------------------------------------------------------------------------------------
run("opt: --noise hide-cosmetic --group-by-concern --walkthrough (3af3d1d)", [
    "--noise", "hide-cosmetic", "--group-by-concern", "--walkthrough", *R2], 0)
run("opt: same, summary JSON", ["--noise", "hide-cosmetic", "--group-by-concern", "--walkthrough", "--format", "json",
                                "--json-detail", "summary", "-o", str(out("3af-options.json")), *R2], 0,
    outputs=[(out("3af-options.json"), "json")],
    asserts=[("walkthrough and concerns kept", lambda o, e: {"walkthrough", "concerns"} <= set(json.loads(
        out("3af-options.json").read_text())))])
run("opt: --paths table", ["--paths", *R1], 0, asserts=[("Paths section", lambda o, e: "Paths" in o)])
run("opt: --paths summary JSON", ["--paths", "--format", "json", "--json-detail", "summary", "-o",
                                  str(out("c7-paths.json")), *R1], 0, outputs=[(out("c7-paths.json"), "json")],
    asserts=[("appendices.paths", lambda o, e: "paths" in json.loads(out("c7-paths.json").read_text())["appendices"])])
run("opt: --color always", ["--color", "always", *R1], 0, asserts=[("ANSI escapes", lambda o, e: "\x1b[" in o)])
run("opt: --color never", ["--color", "never", *R1], 0, asserts=[("no ANSI", lambda o, e: "\x1b[" not in o)])
run("opt: NO_COLOR with --color auto", [*R1], 0, env={**ENV, "NO_COLOR": "1"},
    asserts=[("no ANSI", lambda o, e: "\x1b[" not in o)])
run("opt: --width 80", ["--width", "80", *R2], 0,
    asserts=[("triage rows fit 80 columns", lambda o, e: all(
        len(line) <= 80 for line in lines_without_color(o) if line.startswith(("ADDED", "MODIFIED", "REMOVED",
                                                                                "CHANGE", "--------"))))])
run("opt: COLUMNS is ignored off a terminal", [*R2], 0, env={**ENV, "COLUMNS": "60"},
    asserts=[("not cut", lambda o, e: any(len(line) > 60 for line in o.splitlines()))])
run("opt: --timings", ["--timings", *R1], 0, asserts=[("timing keys", lambda o, e: {
    "analysis", "concerns", "firstFunctionDelta", "functionDeltas", "loadRevisions", "parseAndTriage", "render",
    "total", "write"} <= set(json.loads([line for line in e.splitlines() if line.startswith("{")][-1])))])
run("opt: --timings with --report and ranges", ["--timings", "--report", str(out("c7a44c1-full.json")),
                                                "--format", "ranges"], 0,
    asserts=[("readReport and changedPaths", lambda o, e: {"readReport", "changedPaths"} <= set(json.loads(
        [line for line in e.splitlines() if line.startswith("{")][-1])))])
run("opt: --jobs 1", ["--jobs", "1", *R1], 0, asserts=[("same output", lambda o, e: o == default.stdout_text)])

# --- Exit codes ----------------------------------------------------------------------------------------------------
run("exit: --fail-on affected → 2 after writing -o", ["--fail-on", "affected", "-o", str(out("gate.txt")), *R1], 2,
    asserts=[("stderr names it", lambda o, e: "--fail-on tripped" in e and "affected" in e),
             ("output written", lambda o, e: out("gate.txt").stat().st_size > 0)])
run("exit: --fail-on added → 0", ["--fail-on", "added", *R1], 0)
run("exit: --fail-on any → 2", ["--fail-on", "any", *R1], 2)
run("exit: --fail-on behavioral --noise hide-cosmetic (3af3d1d) → 2", ["--fail-on", "behavioral", "--noise",
                                                                         "hide-cosmetic", *R2], 2)
run("exit: unknown format → 64", ["--format", "bogus", *R1], 64)
run("exit: unknown --fail-on → 64", ["--fail-on", "bogus", *R1], 64)
run("exit: explain --at with a column → 64", ["explain", "--at",
                                               "Sources/FlowDeltaFlow/SourceControlFlowBuilder.swift:290:5", *R1], 64)
run("exit: two outputs to one path → 64", ["-o", str(out("same.txt")), "--emit", f"json={out('same.txt')}", *R1], 64)

# --- Subcommands ---------------------------------------------------------------------------------------------------
for sub in ("analyze", "explain", "interdiff", "paths", "stack", "conflicts"):
    run(f"help {sub}", ["help", sub], 0)
run("paths: text", ["paths", *R1], 0)
run("paths: markdown", ["paths", "--format", "markdown", *R1], 0)
run("paths: json", ["paths", "--format", "json", "-o", str(out("paths.json")), *R1], 0,
    outputs=[(out("paths.json"), "json")])
run("paths: --function lowerSwitch", ["paths", "--function", "lowerSwitch", *R1], 0)
run("paths: --function no match → 1", ["paths", "--function", "noSuchFunction", *R1], 1)
run("paths: from a full report", ["paths", "--report", str(out("c7a44c1-full.json"))], 0)
run("paths: Python history", ["paths", *R3], 0)
affected_line = "Sources/FlowDeltaFlow/SourceControlFlowBuilder.swift:290"
run("explain: --at (target, affected node)", ["explain", "--at", affected_line, *R1], 0,
    asserts=[("affected by data", lambda o, e: "affected" in o and "data" in o)])
run("explain: --at --base (removed let label)", ["explain", "--at",
                                                 "Sources/FlowDeltaFlow/SourceControlFlowBuilder.swift:289",
                                                 "--base", *R1], 0, asserts=[("removed", lambda o, e: "removed" in o)])
run("explain: --at json", ["explain", "--at", affected_line, "--format", "json", "-o", str(out("explain.json")), *R1],
    0, outputs=[(out("explain.json"), "json")])
run("explain: --at markdown --paths", ["explain", "--at", affected_line, "--format", "markdown", "--paths", *R1], 0)
run("explain: --function lowerSwitch", ["explain", "--function", "lowerSwitch", *R1], 0)
summary = json.loads(out("c7a44c1-summary.json").read_text())
affected_id = next(node["id"] for file in summary["files"] for function in file.get("functions", [])
                   for node in function["nodes"] if node["state"] == "affected")
run("explain: --node <affected id>", ["explain", "--node", affected_id, *R1], 0)
run("explain: --at a line outside any changed function → 1", ["explain", "--at", "Sources/FlowDeltaFlow/SourceControlFlowBuilder.swift:3",
                                                 *R1], 1)
run("explain: from a full report", ["explain", "--report", str(out("c7a44c1-full.json")), "--at", affected_line], 0)
inter = SCRATCH / "inter"
run("interdiff: ranges (scratch)", ["interdiff", "main..topic-v1", "main..topic-v2"], 0, cwd=inter,
    asserts=[("! total", lambda o, e: re.search(r"^\s*\d+: ! .*total", o, re.M)),
             ("> count", lambda o, e: re.search(r"^\s*\d+: > .*count", o, re.M))])
run("interdiff: --all json (scratch)", ["interdiff", "--all", "--format", "json", "-o", str(out("interdiff.json")),
                                        "main..topic-v1", "main..topic-v2"], 0, cwd=inter,
    outputs=[(out("interdiff.json"), "json")])
run("interdiff: markdown (scratch)", ["interdiff", "--format", "markdown", "main..topic-v1", "main..topic-v2"], 0,
    cwd=inter)
run("interdiff: save v1 report", ["--format", "json", "-o", str(out("v1.json")), "main", "topic-v1"], 0, cwd=inter)
run("interdiff: save v2 report", ["--format", "json", "-o", str(out("v2.json")), "main", "topic-v2"], 0, cwd=inter)
run("interdiff: --from-report --to-report", ["interdiff", "--from-report", str(out("v1.json")), "--to-report",
                                             str(out("v2.json"))], 0, cwd=inter,
    asserts=[("! total", lambda o, e: re.search(r"^\s*\d+: ! .*total", o, re.M))])
run("interdiff: real history (c7a44c1~2..~1 vs c7a44c1~2..c7a44c1)", ["interdiff", "c7a44c1~2..c7a44c1~1",
                                                                      "c7a44c1~2..c7a44c1"], 0)
run("stack: text", ["stack", *R1], 0, asserts=[("file-aligned", lambda o, e: "File-aligned: yes" in o)])
run("stack: json", ["stack", "--format", "json", "-o", str(out("stack.json")), *R1], 0,
    outputs=[(out("stack.json"), "json")])
# Since G1, c7a44c1 is one concern and plans as one slice, so merging is tried on 3af3d1d.
run("stack: markdown --merge 1,2 (3af3d1d)", ["stack", "--format", "markdown", "--merge", "1,2", *R2], 0)
run("stack: --move SyntaxNode:1", ["stack", "--move", "SyntaxNode:1", *R1], 0)
run("stack: --script graphite", ["stack", "--script", "graphite", *R1], 0)
run("stack: --script git on a plan that is not file-aligned → 1", ["stack", "--script", "git", *R2], 1)
run("stack: --script git", ["stack", "--script", "git", "--branch-prefix", "smoke", "-o", str(out("stack.sh")), *R1],
    0)
conf = SCRATCH / "conf"
run("conflicts: text (scratch)", ["conflicts", "left", "right"], 0, cwd=conf,
    asserts=[("findings listed", lambda o, e: "total" in o)])
run("conflicts: --exit-code → 2", ["conflicts", "--exit-code", "left", "right"], 2, cwd=conf)
run("conflicts: json", ["conflicts", "--format", "json", "-o", str(out("conflicts.json")), "left", "right"], 0,
    cwd=conf, outputs=[(out("conflicts.json"), "json")])
run("conflicts: markdown --max-findings 1", ["conflicts", "--format", "markdown", "--max-findings", "1", "left",
                                             "right"], 0, cwd=conf)
run("conflicts: --base main", ["conflicts", "--base", "main", "left", "right"], 0, cwd=conf)
run("conflicts: real history (A1 tip vs A2 tip)", ["conflicts", left_tip, right_tip], 0)

# --- The stack script, run only in the temporary clone ---------------------------------------------------------------
stack_clone = SCRATCH / "clone-stack"
script = subprocess.run(["sh", str(out("stack.sh"))], cwd=stack_clone, capture_output=True, text=True)
problems = [] if script.returncode == 0 else [f"exit {script.returncode}: {script.stderr.strip()[:300]}"]
branches = git("for-each-ref", "--format=%(refname:short)", "refs/heads/smoke/", cwd=stack_clone).splitlines()
notes: list[str] = []
if not branches:
    problems.append("the script created no branches")
else:
    if git("diff", "--name-only", "c7a44c1", branches[-1], cwd=stack_clone):
        problems.append("the top branch differs from c7a44c1")
    # Defect 1 in notes/019: a branch must not use lowerSwitch's new property before a branch defines it.
    for branch in branches:
        # `git grep` exits 1 when nothing matches, so read its status rather than raising on it.
        found = subprocess.run(["git", "grep", "-q", "flowCaseSourceHeader", branch, "--", "Sources"],
                               cwd=stack_clone).returncode
        defined = subprocess.run(["git", "grep", "-q", "var flowCaseSourceHeader", branch, "--", "Sources"],
                                 cwd=stack_clone).returncode
        if found > 1 or defined > 1:
            problems.append(f"git grep failed on {branch} (exit {max(found, defined)})")
        elif found == 0 and defined != 0:
            problems.append(f"{branch} uses flowCaseSourceHeader without defining it")
    notes = [f"branches {branches}; top == c7a44c1; no branch uses flowCaseSourceHeader before defining it"]
results.append({"case": "stack: run the git script in a temporary clone", "argv": f"sh {out('stack.sh')}",
                "cwd": os.path.relpath(stack_clone, REPO), "exit": script.returncode, "expect": 0,
                "ok": not problems, "problems": problems, "notes": notes if not problems else [], "stdout_bytes": 0})
rerun = subprocess.run(["sh", str(out("stack.sh"))], cwd=stack_clone, capture_output=True, text=True)
results.append({"case": "stack: rerunning the script refuses existing branches", "argv": f"sh {out('stack.sh')}",
                "cwd": os.path.relpath(stack_clone, REPO), "exit": rerun.returncode, "expect": 1,
                "ok": rerun.returncode == 1 and "already exist" in rerun.stderr,
                "problems": [] if rerun.returncode == 1 else [rerun.stderr.strip()[:300]], "notes": [],
                "stdout_bytes": 0})

(OUT / "results.json").write_text(json.dumps(results, indent=1))
passed = sum(result["ok"] for result in results)
print(f"{passed} of {len(results)} runs passed")
print("| # | Case | Exit (expected) | Result |")
print("|---|---|---|---|")
for index, result in enumerate(results, 1):
    status = "pass" if result["ok"] else "FAIL: " + "; ".join(result["problems"])
    notes = (" — " + "; ".join(result["notes"])) if result["notes"] else ""
    print(f"| {index} | {result['case']} | {result['exit']} ({result['expect']}) | {status}{notes} |")
sys.exit(0 if passed == len(results) else 1)
