# M4 CLI smoke matrix

Release `flowdelta` 0.4.0 at `5b1cb92` (after G1's precision rounds, L2, M14's still fixes and the PR #27 review
fixes), run on 2026-12-03 at 10:05 (load average 23–34), in 48 s.
Command, from the repository root after `swift build -c release`, into a new output directory:

```sh
bash notes/artifacts/m4-validation/scratch.sh "$PWD/.build/m4-tmp/scratch" "$PWD"
python3 -I notes/artifacts/m4-validation/smoke.py .build/release/flowdelta . .build/m4-tmp/scratch .build/m4-tmp/smoke
```

**123 of 123 runs passed.** Each row checks the exit status, and every JSON, SARIF, ranges, CodeQL and
pull request comment output is parsed and structurally checked (`checks.py`). `smoke.py` refuses an output
directory that is not empty, and exits 1 unless every run passes.

The first run, at `6318736`, also passed 123 of 123, but showed both defects in `notes/019`. `c7a44c1` was
two concerns, with `FD1001` and `FD1003` in SARIF. Its git stack script made two branches, and the bottom one used
`flowCaseSourceHeader` without defining it. Since G1, `c7a44c1` is one concern and one slice, so `--merge 1,2`
runs on `3af3d1d` instead. Row 122 now checks that no branch uses the property before a branch defines it.
The rerun at `67ac828`, just after G1, also passed 123 of 123. Since `4d5d99e`, `git grep` exiting 1 on a branch
without the property counts as a non-match instead of aborting the run.

| # | Case | Exit (expected) | Result |
|---|---|---|---|
| 1 | rev: default (c7a44c1) | 0 (0) | pass |
| 2 | rev: --show-unchanged | 0 (0) | pass |
| 3 | rev: A..B | 0 (0) | pass |
| 4 | rev: A...B (A1 tip...A2 tip) | 0 (0) | pass |
| 5 | rev: --staged (scratch clone) | 0 (0) | pass |
| 6 | rev: --unstaged (scratch clone) | 0 (0) | pass |
| 7 | rev: --worktree (scratch clone) | 0 (0) | pass |
| 8 | rev: --worktree json | 0 (0) | pass |
| 9 | rev: --staged sarif | 0 (0) | pass — 1 results, rules ['FD1001'] |
| 10 | rev: invalid revision | 1 (1) | pass |
| 11 | rev: Python history (10b891a) | 0 (0) | pass |
| 12 | rev: all languages (2b56e7e, summary JSON) | 0 (0) | pass |
| 13 | fmt c7a44c1: table | 0 (0) | pass |
| 14 | fmt c7a44c1: mermaid | 0 (0) | pass |
| 15 | fmt c7a44c1: mermaid changed scope | 0 (0) | pass |
| 16 | fmt c7a44c1: markdown | 0 (0) | pass |
| 17 | fmt c7a44c1: json summary | 0 (0) | pass |
| 18 | fmt c7a44c1: sarif | 0 (0) | pass — c7a44c1.sarif: 1 results, rules ['FD1001'] |
| 19 | fmt c7a44c1: ranges changed | 0 (0) | pass |
| 20 | fmt c7a44c1: ranges impact | 0 (0) | pass |
| 21 | fmt c7a44c1: ranges functions | 0 (0) | pass |
| 22 | fmt c7a44c1: codeql-ranges | 0 (0) | pass |
| 23 | fmt c7a44c1: pr-comment | 0 (0) | pass |
| 24 | fmt c7a44c1: one run, seven --emit | 0 (0) | pass — log.sarif: 1 results, rules ['FD1001'] |
| 25 | fmt c7a44c1: --report summary → table | 0 (0) | pass |
| 26 | fmt 3af3d1d: table | 0 (0) | pass |
| 27 | fmt 3af3d1d: mermaid | 0 (0) | pass |
| 28 | fmt 3af3d1d: mermaid changed scope | 0 (0) | pass |
| 29 | fmt 3af3d1d: markdown | 0 (0) | pass |
| 30 | fmt 3af3d1d: json summary | 0 (0) | pass |
| 31 | fmt 3af3d1d: sarif | 0 (0) | pass — 3af3d1d.sarif: 52 results, rules ['FD1001', 'FD1003'] |
| 32 | fmt 3af3d1d: ranges changed | 0 (0) | pass |
| 33 | fmt 3af3d1d: ranges impact | 0 (0) | pass |
| 34 | fmt 3af3d1d: ranges functions | 0 (0) | pass |
| 35 | fmt 3af3d1d: codeql-ranges | 0 (0) | pass |
| 36 | fmt 3af3d1d: pr-comment | 0 (0) | pass |
| 37 | fmt 3af3d1d: one run, seven --emit | 0 (0) | pass — log.sarif: 52 results, rules ['FD1001', 'FD1003'] |
| 38 | fmt 3af3d1d: --report summary → table | 0 (0) | pass |
| 39 | fmt 10b891a-py: table | 0 (0) | pass |
| 40 | fmt 10b891a-py: mermaid | 0 (0) | pass |
| 41 | fmt 10b891a-py: mermaid changed scope | 0 (0) | pass |
| 42 | fmt 10b891a-py: markdown | 0 (0) | pass |
| 43 | fmt 10b891a-py: json summary | 0 (0) | pass |
| 44 | fmt 10b891a-py: sarif | 0 (0) | pass — 10b891a-py.sarif: 23 results, rules ['FD1001'] |
| 45 | fmt 10b891a-py: ranges changed | 0 (0) | pass |
| 46 | fmt 10b891a-py: ranges impact | 0 (0) | pass |
| 47 | fmt 10b891a-py: ranges functions | 0 (0) | pass |
| 48 | fmt 10b891a-py: codeql-ranges | 0 (0) | pass |
| 49 | fmt 10b891a-py: pr-comment | 0 (0) | pass |
| 50 | fmt 10b891a-py: one run, seven --emit | 0 (0) | pass — log.sarif: 23 results, rules ['FD1001'] |
| 51 | fmt 10b891a-py: --report summary → table | 0 (0) | pass |
| 52 | fmt c7a44c1: json full | 0 (0) | pass |
| 53 | fmt 10b891a-py: json full | 0 (0) | pass |
| 54 | fmt c7a44c1: --report full → table | 0 (0) | pass |
| 55 | fmt c7a44c1: --report full → codeql-ranges without --ranges-root | 64 (64) | pass |
| 56 | fmt c7a44c1: --report full → codeql-ranges with --ranges-root | 0 (0) | pass |
| 57 | fmt c7a44c1: --report summary with --walkthrough is refused | 1 (1) | pass |
| 58 | fmt c7a44c1: --report summary with --format ranges is refused | 1 (1) | pass |
| 59 | fmt c7a44c1: --report summary --fail-on affected | 2 (2) | pass |
| 60 | fmt c7a44c1: paths subcommand from summary is refused | 1 (1) | pass |
| 61 | opt: --noise hide-cosmetic --group-by-concern --walkthrough (3af3d1d) | 0 (0) | pass |
| 62 | opt: same, summary JSON | 0 (0) | pass |
| 63 | opt: --paths table | 0 (0) | pass |
| 64 | opt: --paths summary JSON | 0 (0) | pass |
| 65 | opt: --color always | 0 (0) | pass |
| 66 | opt: --color never | 0 (0) | pass |
| 67 | opt: NO_COLOR with --color auto | 0 (0) | pass |
| 68 | opt: --width 80 | 0 (0) | pass |
| 69 | opt: COLUMNS is ignored off a terminal | 0 (0) | pass |
| 70 | opt: --timings | 0 (0) | pass |
| 71 | opt: --timings with --report and ranges | 0 (0) | pass |
| 72 | opt: --jobs 1 | 0 (0) | pass |
| 73 | exit: --fail-on affected → 2 after writing -o | 2 (2) | pass |
| 74 | exit: --fail-on added → 0 | 0 (0) | pass |
| 75 | exit: --fail-on any → 2 | 2 (2) | pass |
| 76 | exit: --fail-on behavioral --noise hide-cosmetic (3af3d1d) → 2 | 2 (2) | pass |
| 77 | exit: unknown format → 64 | 64 (64) | pass |
| 78 | exit: unknown --fail-on → 64 | 64 (64) | pass |
| 79 | exit: explain --at with a column → 64 | 64 (64) | pass |
| 80 | exit: two outputs to one path → 64 | 64 (64) | pass |
| 81 | help analyze | 0 (0) | pass |
| 82 | help explain | 0 (0) | pass |
| 83 | help interdiff | 0 (0) | pass |
| 84 | help paths | 0 (0) | pass |
| 85 | help stack | 0 (0) | pass |
| 86 | help conflicts | 0 (0) | pass |
| 87 | paths: text | 0 (0) | pass |
| 88 | paths: markdown | 0 (0) | pass |
| 89 | paths: json | 0 (0) | pass |
| 90 | paths: --function lowerSwitch | 0 (0) | pass |
| 91 | paths: --function no match → 1 | 1 (1) | pass |
| 92 | paths: from a full report | 0 (0) | pass |
| 93 | paths: Python history | 0 (0) | pass |
| 94 | explain: --at (target, affected node) | 0 (0) | pass |
| 95 | explain: --at --base (removed let label) | 0 (0) | pass |
| 96 | explain: --at json | 0 (0) | pass |
| 97 | explain: --at markdown --paths | 0 (0) | pass |
| 98 | explain: --function lowerSwitch | 0 (0) | pass |
| 99 | explain: --node <affected id> | 0 (0) | pass |
| 100 | explain: --at a line outside any changed function → 1 | 1 (1) | pass |
| 101 | explain: from a full report | 0 (0) | pass |
| 102 | interdiff: ranges (scratch) | 0 (0) | pass |
| 103 | interdiff: --all json (scratch) | 0 (0) | pass |
| 104 | interdiff: markdown (scratch) | 0 (0) | pass |
| 105 | interdiff: save v1 report | 0 (0) | pass |
| 106 | interdiff: save v2 report | 0 (0) | pass |
| 107 | interdiff: --from-report --to-report | 0 (0) | pass |
| 108 | interdiff: real history (c7a44c1~2..~1 vs c7a44c1~2..c7a44c1) | 0 (0) | pass |
| 109 | stack: text | 0 (0) | pass |
| 110 | stack: json | 0 (0) | pass |
| 111 | stack: markdown --merge 1,2 (3af3d1d) | 0 (0) | pass |
| 112 | stack: --move SyntaxNode:1 | 0 (0) | pass |
| 113 | stack: --script graphite | 0 (0) | pass |
| 114 | stack: --script git on a plan that is not file-aligned → 1 | 1 (1) | pass |
| 115 | stack: --script git | 0 (0) | pass |
| 116 | conflicts: text (scratch) | 0 (0) | pass |
| 117 | conflicts: --exit-code → 2 | 2 (2) | pass |
| 118 | conflicts: json | 0 (0) | pass |
| 119 | conflicts: markdown --max-findings 1 | 0 (0) | pass |
| 120 | conflicts: --base main | 0 (0) | pass |
| 121 | conflicts: real history (A1 tip vs A2 tip) | 0 (0) | pass |
| 122 | stack: run the git script in a temporary clone | 0 (0) | pass — branches ['smoke/1-genericcontrolflowbuilder-and-2-related-changes']; top == c7a44c1; no branch uses flowCaseSourceHeader before defining it |
| 123 | stack: rerunning the script refuses existing branches | 1 (1) | pass |
