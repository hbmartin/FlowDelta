# M4 validation record

Date: 2026-12-02

Result: **pre-release validation of `0.4.0` passed at `6318736`; the final release gate is still open** (see [Open before tagging](#open-before-tagging)).

Validation began after `notes/018-m4-implementation.md` recorded waves 0–5. It ran against `claude/m4-next` at `6318736`, which holds everything except M14 (accessibility and the Explain UI). M14 was running at the same time, so this record leaves out its UI and the final gate.

**Machine.**
- Apple M2 Pro (10 cores, 32 GB) on macOS 27.0.1.
- Swift 6.4.2 (Xcode 27.2) and git 2.54.0.
- CI builds with Xcode 26.0 and Swift 6.2.
- M14 was building and testing on the same machine throughout, so every timing below gives the load average (`uptime`) it ran under.

The commands and results of the CLI smoke matrix, the performance gate and the determinism digests are in `notes/artifacts/m4-validation/`.

## Package results

The integrator ran the full gate at `6318736`:

- **Style.** Pinned SwiftFormat lint and SwiftLint strict reported no violations.
- **Debug suite.** `swift test` passed 1,394 tests with 0 failures.
- **Extension.** `Extensions/FlowDeltaIndexStore` passed its 5 tests, and its release build passed. These run from a directory named `FlowDelta`, because the extension resolves the root package by that path's name.
- **Coverage.** The Xcode result bundle passed `scripts/check_coverage.py` at **96.46% across 229 files**, and every tracked per-file floor was met.
  - The overall floor is still 95.82%.
  - 0.3.0 measured 95.12% across 58 files.
- **Release build.** `swift build -c release` passed.
- **Native UI.** The UI bundle passed 171 of 171 tests twice at `faf6e9e`: with this Mac's Reduce Motion on, and with it forced off as on CI runners.

My own runs at `6318736`:

- **Release build.** `swift build -c release` took 157 s wall (356 s user), at load average 13 → 11.
- **Instrumented suite.** `swift test --enable-code-coverage` passed every bundle, **1,395 XCTest cases with 0 failures**: Analysis 453, Core 357, Export 201, UI 171, CLI 136, Git 46 and Layout 31.
  - The count is one more than the gate's 1,394. `6318736` adds `testADecodedGraphThatRepeatsANodeIDBuildsOneDeltaPerID`, so the gate's count probably came from just before it.
  - The command still exited 1, from its coverage export; see [Coverage dogfood](#coverage-dogfood).
- **Action scripts.** `/bin/bash action/test.sh .build/release/flowdelta` passed all 105 checks in 2.9 s, at load average 4.3. It runs under macOS's bash 3.2, the bash the Action may get, and uses a fake `gh`, so it never touches the network. It does not replace `action-test.yml`.
- **Minimality suite.** All 30 cases in `Tests/FlowDeltaAnalysisTests/Fixtures/Minimality/` have `pending: []`.
- **Goldens.** `git diff 4c18584 6318736 -- Tests/FlowDeltaExportTests/Fixtures/` only adds `default-json.txt`, `default-json-summary.txt` and `default-sarif.txt`. The default table, Mermaid and Markdown goldens are byte-identical to `0.3.6`.

## Acceptance cases

Release CLI, `flowdelta --version` = `0.4.0`.

| Command | Expected (`notes/017`) | Result |
| --- | --- | --- |
| `flowdelta --format mermaid c7a44c1~1 c7a44c1` | `lowerSwitch`: 0 added, 1 removed (`let label`), 2 modified, 1 affected (`caseNodes.append`, data); every "after for" join retained; no classification | **Pass.** 0/1/2/1. The affected node's link is `data`, mechanism `definitionChanged`, symbol `caseNode`. All three "after for" joins are `:::retained`, and `classifications` is empty (summary JSON). |
| `flowdelta 3af3d1d~1 3af3d1d` | `collectSyntax`, `steps` and `choose` MODIFIED with tier `signature`; new overloads stay ADDED | **Pass.** `collectSyntax` is `signature 77%`, `FlowWalkthrough.steps(for:disambiguate:policy:)` is `signature 90%`, and `FlowGraphView.choose(_:takeFocus:)` is `signature 81%`. `GitCLIRevisionProvider.init(executableURL:environment:)` and `FlowDeltaCommand.run(gitEnvironment:)` stay ADDED. The summary is 27 added, 2 removed and 42 modified, against 32, 3 and 41 on `0.3.6`. |

The minimality suite pins the other two acceptance cases. A statement after an `if` whose condition changed is not affected, and a statement after an early return added under an unchanged `if` is.

## Determinism

| Run (load average) | Result |
| --- | --- |
| `scripts/check_determinism.sh --runs 4 3af3d1d~1 3af3d1d c7a44c1~1 c7a44c1` (7) | Identical across 4 processes: `c0d74ca3…18e7` (3af3d1d), `9c8733bf…f19c` (c7a44c1). |
| `scripts/determinism_digests.sh` (7) | Full and summary digests in `notes/artifacts/m4-validation/determinism-digests.txt`; each JSON written twice and equal. |
| `--jobs 1` against the default concurrency (7) | Full and summary JSON byte-identical for both ranges. |
| `flowdelta-bench determinism --runs 3 --sample 10 --data-dir Fixtures/synthetic` (90) | 15 samples, identical JSON in 3 processes. |

On `0.3.6`, `3af3d1d~1..3af3d1d` gave a different SHA on every run (`notes/017`). Cross-platform identity, macOS against Linux, is checked only by the CI `determinism` job.

## Performance

`python3 -I scripts/perf_gate.py --report-only`, median of 5 runs after a warm-up, at load average 6–11. This Mac is not the budget's `macos-15` runner.

| Range | Files | Parse and triage per file | First function delta | First delta after triage |
| --- | ---: | ---: | ---: | ---: |
| `3af3d1d~1..3af3d1d` | 14 | 14.4 ms (budget 200) | 204.0 ms (budget 1,000) | 3.4 ms (budget 250) |
| `c5bb248..ba43e54` | 46 | 9.7 ms (budget 200) | 451.1 ms (budget 2,000) | 3.8 ms (budget 250) |

Both ranges meet the plan's targets: under 200 ms per file for parse and triage, and under 1 s to the first delta on the 14-file range.

Whole runs, `flowdelta --timings` with table output, median of 5 after a warm-up, at load average 8–11 (`timings.py`):

| Range | 0.3.6 wall (`notes/017`) | 0.4.0 wall median | `total` | `loadRevisions` | `parseAndTriage` | `firstFunctionDelta` | `functionDeltas` | `concerns` |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `3af3d1d~1..3af3d1d` | 2.7–3.1 s | 569 ms | 551 ms | 182 ms | 243 ms | 250 ms | 64 ms | 27 ms |
| `c5bb248..ba43e54` | 7.7–10.3 s | 984 ms | 973 ms | 197 ms | 478 ms | 481 ms | 164 ms | 94 ms |

That is about 5× faster on the 14-file range and 8–10× on the 46-file range. Most of the gain comes from building flow graphs only for changed callables (B4).

JSON sizes, measured from standard output with `json_size.py`:

| Range | Full JSON | Indentation share | Summary JSON |
| --- | ---: | ---: | ---: |
| `c7a44c1~1..c7a44c1` | 55.4 MB | 74.5% | 105 KB |
| `3af3d1d~1..3af3d1d` | 421.9 MB | 74.3% | 1.71 MB |
| `c5bb248..ba43e54` | 1,092.8 MB | 74.1% | 6.63 MB |

The summary is 247× and 165× smaller on the two larger ranges, as the README says. B8 measured that compact JSON would be about 4.6× smaller. It is deferred, because the goldens are pretty-printed.

## CLI smoke matrix

Run with `smoke.py` over the release binary at `6318736`, at load average 23–46. **123 of 123 runs exited as expected, and every output passed its structural check.**

After G1, I updated two cases to the plan G1 produces, and reran the matrix at `67ac828` (load average 58–72): **123 of 123 again.** That run's table is `notes/artifacts/m4-validation/cli-smoke-results.md`.

`smoke.py` now refuses an output directory that is not empty, and exits 1 unless every run passes. The bots that reviewed PR #27 asked for both.

Real history covers four kinds of change:
- `c7a44c1` and `3af3d1d` (Swift);
- `10b891a` (Python: `scripts/perf_gate.py` and its tests);
- `2b56e7e` (the minimality fixtures in all five languages);
- the A1 and A2 branch tips (`A...B`).

Scratch repositories are made by `scratch.sh`:
- `conf`: two branches that change one Swift function and both add `describe()`;
- `inter`: two iterations of one topic;
- `clone-stage`: a clone with staged, unstaged and untracked edits;
- `clone-stack`: a clean clone for the stack script.

- **Revisions.**
  - The default output hides UNCHANGED rows and `--show-unchanged` lists them.
  - `A..B` is identical to the two-argument form.
  - `A...B` is identical to `$(git merge-base A B)..B` and differs from `A..B`.
  - In the scratch clone, `--staged`, `--unstaged` and `--worktree` each show exactly their side of the edits; the untracked file appears only with `--worktree`.
  - An invalid revision exits 1.
- **Formats**, on each of `c7a44c1`, `3af3d1d` and `10b891a`:
  - table, Mermaid (full and `--mermaid-scope changed`), Markdown;
  - full and summary JSON;
  - SARIF;
  - ranges in all three scopes;
  - `codeql-ranges`;
  - `pr-comment`.

  One run with seven `--emit` outputs writes files byte-identical to the separate `--format` runs.
- **SARIF.** `checks.py` checks every log against the SARIF 2.1.0 schema's required properties and value rules, written from the OASIS schema rather than from FlowDelta's own test helper:
  - `version` and `runs`;
  - `tool.driver.name`, and unique rule IDs;
  - each result's `message`, `level` and `ruleIndex`;
  - `artifactLocation`;
  - regions with 1-based lines and columns, ending no earlier than they start;
  - `threadFlows` and their locations, both non-empty;
  - unique `relatedLocations`, and string `partialFingerprints`;
  - at least one location per result, which GitHub needs.

  All passed: 2 results for `c7a44c1` (`FD1001`, `FD1003`), 52 for `3af3d1d` and 23 for `10b891a`. After G1, `c7a44c1` has 1 (`FD1001`), and the others are unchanged.
- **Reading reports back.**
  - `--report` with a summary or a full report writes the same table as the analysis.
  - From a summary, `--walkthrough`, `--format ranges` and `paths` are refused with exit 1, and each message names `--json-detail full`.
  - A summary checks `--fail-on affected` with exit 2.
  - `codeql-ranges` from a report exits 64 without `--ranges-root`.
- **Options.**
  - `--noise hide-cosmetic --group-by-concern --walkthrough` passed. `--paths` adds the Paths section and `appendices.paths`.
  - Colour: `--color always` writes ANSI escapes, while `--color never` and `NO_COLOR` write none.
  - Width: `--width 80` fits the triage table, and `COLUMNS` is ignored off a terminal.
  - `--timings` writes every documented key, plus `readReport` and `changedPaths` when they apply.
  - `--jobs 1` gives the same output.
  - New output files are mode `0600`. A replaced `0644` file keeps `0644`.
- **Exit codes.**
  - `--fail-on affected` and `--fail-on any` exit 2 after writing `-o`, and name the condition on standard error. `--fail-on added` exits 0.
  - `--fail-on behavioral --noise hide-cosmetic` on `3af3d1d` exits 2.
  - These are usage errors and exit 64: an unknown format, an unknown condition, a column in `explain --at`, and two outputs at one path.
- **Subcommands.**
  - `help` works for every subcommand.
  - `paths` writes text, Markdown and JSON, works with `--function`, reads a full report, and handles Python history. An unknown `--function` exits 1.
  - `explain` works by `--at` (target, and `--base` for the removed `let label`), `--function`, `--node` and a full report, in text, Markdown with `--paths`, and JSON. A line outside any changed function exits 1.
  - `interdiff` on the scratch topic shows `! Cart.total` and `> Cart.count()`, from ranges and from saved reports. It also runs on real history.
  - `stack` writes text, JSON and Markdown, and handles `--merge`, `--move` and `--script graphite`. `--script git` on the plan for `3af3d1d`, which is not file-aligned, exits 1.
  - `conflicts` writes text, JSON and Markdown, and handles `--max-findings`, `--base` and real history. `--exit-code` exits 2 when there are findings.
- **Stack script, run only in the temporary clone.** Running the script again refuses, because the branches exist.
  - **At `6318736`.** The `git` script for `c7a44c1` created `smoke/1-…` and `smoke/2-syntaxnode`, and the top branch matches `c7a44c1` exactly. See defect 1 for the bottom branch.
  - **At `67ac828`.** `c7a44c1` plans as one slice, so the script creates one branch, identical to `c7a44c1`. The case now checks that no branch uses `flowCaseSourceHeader` before a branch defines it. `--merge 1,2` moved to `3af3d1d`, because `c7a44c1` has no second slice.

## Coverage dogfood

The tests ran at load average 6 → 4. The export step that followed overlapped a spike to about 155 from M14's build.

- `swift test --enable-code-coverage` built and passed all 1,395 tests in about 4 minutes. The whole command took 762 s wall, most of it in its export step. It then exited 1 with `error: Unable to export code coverage:` and no message.
  - SwiftPM's export step runs `llvm-cov export` (JSON) on `FlowDeltaUITests`.
  - Run by hand, that export reached a peak memory footprint of 129.8 GB (18.1 GB resident) and was killed. The first try exited 137; under `/usr/bin/time -l` it ended on a signal.
  - This is a tooling limit on this machine, not a FlowDelta failure. CI takes macOS coverage from `xcodebuild` and `xccov`, and has no UI bundle on Linux.
- The lcov export of all seven bundles works in 3.6 s and writes 2.1 MB covering 257 source files:

  ```sh
  P=.build/out/Products/Debug
  xcrun llvm-cov export -format=lcov -instr-profile=$P/codecov/default.profdata \
    $P/FlowDeltaAnalysisTests.xctest/Contents/MacOS/FlowDeltaAnalysisTests \
    -object $P/FlowDeltaCLITests.xctest/Contents/MacOS/FlowDeltaCLITests \
    … (Core, Export, Git, Layout and UI the same way) \
    -ignore-filename-regex='(\.build|/Tests/)' > flowdelta.lcov
  ```
- **Analyze.** `flowdelta analyze --coverage flowdelta.lcov --coverage-root "$PWD" 8bf7d17 6318736` (the M11 and B8 review fixes, whose target is the tree just measured) exited 0 in 0.55 s.
  - It reported **"Untested changes: 2 of 507 changed nodes"**, both in `FlowSourceGutterLineElement.accessibilityFrame()` (`FlowSourceGutterView.swift:297–298`).
  - Coverage is unknown for 398 nodes: the changed tests and Python scripts, which the lcov leaves out. Each such file gets a "No coverage file matches" warning.
- **Explain.**
  - `flowdelta explain --at Sources/FlowDeltaUI/FlowSourceGutterView.swift:298 --coverage … 8bf7d17 6318736` prints "Coverage: uncovered; untested lines 298, 299, 300, 301".
  - The same query in JSON, for the covered `FlowSourceMarks.swift:103`, gives `{"status": "covered", "untestedLines": []}`.
- **The gap is real.** No test asks a gutter line element for its screen frame, which only assistive technologies do. M14's accessibility tests are the natural place to cover it.

## Benchmarks

`Benchmarks/FlowDeltaBench` resolves the root package by a path named `FlowDelta`, so it was built in a clone at `.build/m4-tmp/bench/FlowDelta`: 119 s wall at load average 8 → 155. Its dependencies came from the SwiftPM cache, and nothing was fetched.

`flowdelta-bench run --data-dir Fixtures/synthetic` exited 0 in 4.2 s:

| Dataset | Data | Result |
| --- | --- | --- |
| `changeguard` | committed synthetic fixtures | `noiseSafety.hiddenChangingRate` 0.0000 (limit 0.02), `analysis.errorRate` 0 |
| `core` | committed synthetic fixtures | control and data precision, recall and F1 1.0000; `data.resolutionRate` 1.0000 |
| `flowdelta-tangles` | this repository's history (12 synthetic tangles) | At `6318736`: `concerns.meanARI` 0.4377, `concerns.tangledShare` 0.9167, `analysis.errorRate` 0, mean 203 ms and p95 372 ms per comparison. After G1: `concerns.meanARI` 0.5239 (G1's run). |
| `pyref` | not fetched | skipped |
| `atomiccommitbench`, `refdiff-js`, `gumtree-pairs` | stubs | skipped with their recorded reasons |

The synthetic numbers check the adapters, not FlowDelta's accuracy. The real ChangeGuard, CoRe and PyRef runs need `fetch --allow-network` and run only in the weekly `benchmarks.yml` workflow. No `baseline.json` exists yet, so `compare` has nothing to gate against. A mean ARI of 0.44 on the tangles was the starting point for concern grouping. Defect 2 showed one way it split a single intent. G1's member links raised it to 0.52, though one tangle's score dropped because of an earlier link across commits.

## Defects found during validation

D6 does not edit `Sources/` or `Tests/`, so it reported both defects rather than fixing them. **Unit G1 fixed both (`7675a81`, `a7bbee8`; merged `67ac828`).** `notes/018` describes the fix.

Both defects had one cause: nothing linked a change that starts using a member to the change that adds that member. G1's `MemberReferences` now finds those links, under these precision rules:
- the receiver names the definer's type, or the definer is unique and the name is not a common one;
- the use is new in this revision;
- links stay within one language.

Concern grouping joins linked behavioral changes, and the stack planner adds a required `member` edge so the definition lands first.

1. **A stack plan can land a use before its definition.**
   - **Repro:**
     ```sh
     flowdelta stack --script git --branch-prefix smoke c7a44c1~1 c7a44c1 -o stack.sh
     # run stack.sh in a throwaway clone
     ```
   - **What happens.** Slice 1, `GenericControlFlowBuilder` with `lowerSwitch`, uses `branch.flowCaseSourceHeader`. Slice 2, `SyntaxNode`, defines it. So the bottom branch `smoke/1-genericcontrolflowbuilder-and-1-related-change` names `flowCaseSourceHeader` in `SourceControlFlowBuilder.swift`, but no file on it defines that property. The branch would not compile; I checked with `git grep`, not by building.
   - **Cause.** `FlowStackPlanner` takes required edges only from the call graph, and preferred edges only from concern `reference` links. A computed property inside an extension is not an entity of its own, and a member access is not a call, so nothing links the two slices.
   - **Outcome: fixed in G1 (`7675a81`).**
     - A member use is a required `member` dependency, so a definition's slice lands before the slice that uses it. `StackPlannerTests`, `StackPlanMemberEdgeTests` and `MemberReferenceTests` pin it.
     - In `c7a44c1` the two changes now share one concern, so the plan is one slice holding both. G1 checked that every branch passes `swift build` in a clone.
     - The smoke matrix at `67ac828` confirms that no branch uses `flowCaseSourceHeader` before defining it.
2. **A one-intent commit reads as tangled.** In `c7a44c1`, the same split makes `--group-by-concern` report "Tangled revision: 2 separate behavioral concerns". SARIF emits an `FD1003` note, and `--fail-on tangled` trips.
   - **Repro:** `flowdelta --group-by-concern c7a44c1~1 c7a44c1`, or `flowdelta --fail-on tangled c7a44c1~1 c7a44c1`, which exits 2.
   - **Cause.** Concern grouping joins on calls and bare-identifier references only, by design since 0.3. Grouping is a documented heuristic risk (`notes/014`), but in 0.4 it now also drives SARIF, the gate and stack plans.
   - **Outcome: fixed in G1 (`a7bbee8`).** Grouping's new step 3 joins behavioral changes that a member use links. I confirmed each of these on the release build at `67ac828`:
     - `c7a44c1` is one behavioral concern;
     - `--fail-on tangled` exits 0;
     - SARIF has only `FD1001`.

     `3af3d1d` went from 11 concerns to 9 (9 confirmed). The UI fixture still groups as 4 concerns, which is correct.

## Observations

None of these is a FlowDelta defect, and none blocks the release.

3. **`ranges --range-scope changed` lists a modified container's own lines even when only a member changed.** For `c7a44c1` it lists 24 ranges in `SourceControlFlowBuilder.swift`: lines 54–64 (the type's header and stored properties), the blank lines between methods, and the closing brace. Only lines 289–296 changed.
   - **This is documented** in `AffectedRanges.swift`: a non-function declaration lists the lines no nested declaration covers.
   - **Effect.** It errs toward keeping more CodeQL alerts.
   - **README.** It now says this.
   - **Possible fix.** Intersect those lines with the file's diff hunks when the report has them.
4. **Explain and report JSON use 0-based lines.** The feature commands' text and Markdown, SARIF, ranges and `--at` use 1-based lines. `FlowExplanation.oldLine` and `newLine` document this, but `SourceLocation.line` does not, and neither did the README; the README now does.
5. **`swift test --enable-code-coverage` fails at its export step on this machine**, as described in [Coverage dogfood](#coverage-dogfood). Use the lcov export above, or the `xcodebuild` result bundle that `check_coverage.py` reads.

## README corrections

Checked against `--help`, the runs above and the source:

- **Region collapse.** The summary label is "for …" with no "(N nodes)". The node draws the count as a caption, and its accessibility label reads "Collapsed: for loop, 7 unchanged nodes" (`FlowGraphCollapse.swift`).
- **Def-use.** Swift, TypeScript and JavaScript read def-use from the identifier leaves of each statement's syntax, not from text. `affected` now follows control dependence and names its mechanism.
- **Ranges.** The `ranges` scopes now say what a modified type or extension contributes.
- **JSON lines.** JSON line numbers are 0-based, and every other output is 1-based.
- **Libraries.** The list names the Core models M4 added (graph analysis, coverage, paths, explanations, stack plans, interdiff, conflicts), the concurrent analysis API, and the new exporters.
- **M14.** A marked placeholder held M14's accessibility table and Explain paragraph. They were filled in after M14 merged (`5c8c708`), from M14's own account checked against its source, along with the node menu, the keys, the Tab order, the graph bar's zoom buttons and the new identifiers. This record did not validate M14's UI.

Every other README claim matched `--help` and behavior:

- revisions and ranges;
- formats and options;
- exit codes;
- timing keys;
- JSON sizes (422 MB and 1.09 GB, summaries 1.7 MB and 6.6 MB, about three quarters indentation);
- output file modes;
- the Tab order at `6318736`.

## Open before tagging

> **TODO (integrator): final integration gate.** After M14 merges, re-run the full gate on the final candidate:
> - debug and release suites;
> - the extension (from a directory named `FlowDelta`);
> - format and lint;
> - `check_coverage.py` on a fresh result bundle;
> - the UI bundle with Reduce Motion on and off;
> - the acceptance cases;
> - `check_determinism.sh`;
> - `perf_gate.py --report-only`;
> - this smoke matrix.
>
> Record the commit and the counts here.

> **TODO (CI): Linux, determinism, Action and release.** None of these has run on the final candidate yet:
> - `verify.yml`'s Linux jobs (x86_64 and arm64);
> - the cross-OS `determinism` job (the macOS digests are in `determinism-digests.txt`);
> - `action-test.yml`, which runs the Action built from source on a pull request;
> - a `release.yml` dry run (`workflow_dispatch`), which builds the static musl binaries, smoke-tests them in Alpine and enforces the performance budgets on `macos-15`.
>
> Record the run URLs and results. Waves 1–4 passed CI at `836b0e3`.

> **TODO (M14 / integrator): diagnostic still.** Re-record the reference snapshot deliberately after M14. Save a current still as `notes/artifacts/m4-reference-review.png`, and inspect it at full resolution for:
> - no clipping;
> - centred labels;
> - nested back-edge lanes;
> - each state's non-colour cue;
> - a collapsed summary;
> - the gutter.

> **TODO (integrator): clean exact-pin consumer gate.** Run a clean executable package that resolves FlowDelta at exact version `0.4.0`, as in `notes/014`. It should link Core, Analysis, Git, Export, Layout and UI, then build and run. This needs the tag, so it runs after the user's go-ahead.

> **TODO (integrator): coverage floor ratchet.** The macOS floor is 95.82% against 96.46% measured. Run `check_coverage.py --record-improvements` on the final result bundle. The Linux floor (`coverage-baseline-linux.json`, 90.0) can be raised only from a CI Linux run. Raise the performance budgets only from `macos-15` medians (`perf_gate.py --medians` from the `perf-medians` artifact), never from this Mac.

## Accepted risks and deferrals

- **Heuristics.** Concern grouping and stack ordering are heuristic. G1 fixed defects 1 and 2, but member links rely on receivers and names, not types:
  - A new `.name` read on an unrelated receiver still links when only one changed entity defines that name and the name is not on the common list.
  - A use whose receiver names no type misses when several changes define the name. Path delta paths come from syntax and may be infeasible. Conflict findings are prompts, not verdicts.
- **Lexical facts.** Def-use is per statement and intraprocedural. Swift, TypeScript and JavaScript facts are syntax leaves, not full binding rules.
- **VoiceOver not run.** Nobody ran real VoiceOver over the 0.4 review. The accessibility tests drive the AppKit accessibility API directly. They check reading order, region groups, node actions, rotor searches and that focusing a result selects it.
  - **Unverified.** Whether VoiceOver sets `AXFocused` on the node a rotor moves to. Since `d545f84`, rotor searches select nothing, and a node is selected only when it is focused (`setAccessibilityFocused`).
  - **Effect if it does not.** VoiceOver would read the rotor's result, but the review's selection, source pane and host state would not follow it.
  - **Check.** A manual VoiceOver pass over the rotors would settle it.
- **JSON size.** Full JSON is large (1.09 GB for 46 files). Use `--json-detail summary` in CI. Compact JSON is deferred.
- **Deferred beyond 0.4.0:**
  - MCP tools and agent context export;
  - the LLM claim checker;
  - interdiff, conflict and stack-editing UI;
  - hunk-level stack scripts;
  - SMT path feasibility;
  - full Brandes–Köpf layout;
  - a gh-stack flavour.
