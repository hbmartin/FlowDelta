# M4 validation record

Date: 2026-12-02

Result: **pre-release validation passed at `6318736`, the follow-up gate passed at `f87fd91`, and the release dry run passed at `f729592`.** The PR #27–#32 fixes need verification on the new candidate before tagging. See [PR review follow-ups](#pr-review-follow-ups) and [Open before tagging](#open-before-tagging).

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

**Rerun at `5b1cb92`** (after G1, whose member links change both acceptance outputs), load average 25–39:

| Run | Result |
| --- | --- |
| `scripts/check_determinism.sh --runs 4 3af3d1d~1 3af3d1d c7a44c1~1 c7a44c1` | Identical across 4 processes in 37 s: `9819e6e2…06a6` (3af3d1d), `d83cf834…606a` (c7a44c1). |
| `scripts/determinism_digests.sh` | Full `d83cf834…606a` and summary `7233dbfd…e041` (c7a44c1); full `9819e6e2…06a6` and summary `974f21db…cf8b` (3af3d1d). `determinism-digests.txt` now holds these. |
| `--jobs 1` | Full JSON identical to the concurrent run for both ranges. |

On `0.3.6`, `3af3d1d~1..3af3d1d` gave a different SHA on every run (`notes/017`). The CI `determinism` job checks that macOS and Linux agree; see [CI](#ci).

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

`smoke.py` now refuses an output directory that is not empty, and exits 1 unless every run passes. The bots that reviewed PR #27 asked for both. Since `4d5d99e`, `git grep` exiting 1 on a branch without the property is a non-match; before, it aborted the run.

**Rerun at `5b1cb92`**, after G1's precision rounds, L2, M14's still fixes and the review fixes, at load average 23–34. **123 of 123 pass, in 48 s.** That run's table is now `notes/artifacts/m4-validation/cli-smoke-results.md`. The SARIF counts are unchanged from `67ac828`: 1 result for `c7a44c1` (`FD1001`), 52 for `3af3d1d` and 23 for `10b891a`.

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
  - **At `67ac828` and `5b1cb92`.** `c7a44c1` plans as one slice, so the script creates one branch, identical to `c7a44c1`. The case now checks that no branch uses `flowCaseSourceHeader` before a branch defines it. `--merge 1,2` moved to `3af3d1d`, because `c7a44c1` has no second slice.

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
| `flowdelta-tangles` | this repository's history (12 synthetic tangles) | At `6318736`: `concerns.meanARI` 0.4377, `concerns.tangledShare` 0.9167, `analysis.errorRate` 0, mean 203 ms and p95 372 ms per comparison. After G1 (G1's run, at `5b1cb92`): `concerns.meanARI` 0.5219, `concerns.tangledShare` 0.9167. |
| `pyref` | not fetched | skipped |
| `atomiccommitbench`, `refdiff-js`, `gumtree-pairs` | stubs | skipped with their recorded reasons |

The synthetic numbers check the adapters, not FlowDelta's accuracy. The real ChangeGuard, CoRe and PyRef runs need `fetch --allow-network` and run only in the weekly `benchmarks.yml` workflow. No `baseline.json` exists yet, so `compare` has nothing to gate against. A mean ARI of 0.44 on the tangles was the starting point for concern grouping. Defect 2 showed one way it split a single intent. G1's member links raised it to 0.52, and tangledShare stayed at 0.9167. G1's first round had dropped tangledShare to 0.8333 through false links, and its precision rounds removed them (`notes/018`).

## Defects found during validation

D6 does not edit `Sources/` or `Tests/`, so it reported both defects rather than fixing them. **Unit G1 fixed both.** Its first round is `7675a81` and `a7bbee8` (merged `67ac828`), and its two precision rounds are `6e1aa6f`, `fca3900` and `ef3f4e0` (merged `903adb6` and `5b1cb92`). `notes/018` gives the rules in full.

Both defects had one cause: nothing linked a change that starts using a member to the change that adds it. G1's `MemberReferences` now links a change that starts or stops reading `.name` to the change that adds, changes or removes that member. It links only in two cases:
- through a typed receiver, which links only to its own type;
- through any other variable, only when the member is new or gone by name everywhere in the analyzed files and its name is not a common one.

Links stay within one language.

Concern grouping joins linked behavioral changes. The stack planner turns every link except a body-only one into a required `member` edge: the definition lands first, or the reader that stops using a removed member does.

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
     - The smoke matrix at `67ac828` and at `5b1cb92` confirms that no branch uses `flowCaseSourceHeader` before defining it.
2. **A one-intent commit reads as tangled.** In `c7a44c1`, the same split makes `--group-by-concern` report "Tangled revision: 2 separate behavioral concerns". SARIF emits an `FD1003` note, and `--fail-on tangled` trips.
   - **Repro:** `flowdelta --group-by-concern c7a44c1~1 c7a44c1`, or `flowdelta --fail-on tangled c7a44c1~1 c7a44c1`, which exits 2.
   - **Cause.** Concern grouping joins on calls and bare-identifier references only, by design since 0.3. Grouping is a documented heuristic risk (`notes/014`), but in 0.4 it now also drives SARIF, the gate and stack plans.
   - **Outcome: fixed in G1 (`a7bbee8`).** Grouping's new step 3 joins behavioral changes that a member use links. I confirmed each of these on the release build at `67ac828`, and again at `5b1cb92`:
     - `c7a44c1` is one behavioral concern;
     - `--fail-on tangled` exits 0;
     - SARIF has only `FD1001`.

     `3af3d1d` went from 11 concerns to 9. At `5b1cb92` I also reproduced every count in G1's final re-verify:
     - `c7a44c1`, `d545f84`, `30d3132` and `8f81427` have 1 concern each;
     - `148986d` has 3;
     - `c01fd26` has 3, 2 of them behavioral;
     - `7675a81` has 4;
     - `99b2584` has 3;
     - `3af3d1d` has 9.

     The UI fixture still groups as 4 concerns, which is correct. A known gap remains: `99b2584`'s stripped stack plan has a `.call` name collision, which comes from the call graph, not from member links.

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

## CI

- **Before M4 finished.** Waves 1–4 passed CI at `836b0e3`, the merge of PRs #23 and #24.
- **PR #27, at `bef6581`.** PR #27 carried wave 5, M14 and this record's first two rounds. Both of its workflows passed in full:
  - **`Verify`** ([run 47136254633](https://github.com/hbmartin/FlowDelta/actions/runs/47136254633)):
    - `test` on macOS;
    - `linux` on `ubuntu-24.04` (x86_64) and `ubuntu-24.04-arm`;
    - `determinism` on macOS and both Linux runners, and `determinism (across platforms)`, which compares their digests;
    - `performance`, report only.
  - **`Action test`** ([run 47136254921](https://github.com/hbmartin/FlowDelta/actions/runs/47136254921)): the Action, built from source, on a pull request.
- **At `ef4ff66`.** No CI ran. PR #27 merged at `bef6581` before `ef4ff66` was pushed, so the push started no `pull_request` run. An earlier integrator note called this commit green; that note was wrong, because the checks it read were `bef6581`'s.
- **Merges.** PR #27 merged at `bef6581` (`main` `336028f`). PR #28 continues from there.
- **PR #28, at `a3f3bb2`.** This head has the A7 review fixes, but not B8's, G1's precision rounds, L2 or M14's still fixes. When I checked on 2026-12-03 at 10:14 PST, `gh` reported PR #28 as merged into `main` (`12b2b25`). In its `Verify` run ([run 47165225554](https://github.com/hbmartin/FlowDelta/actions/runs/47165225554)), every job had passed except the macOS `test`, which was still running.
- **PR #29, at `fb595d7`.** It carried the rest of M4 and the first final gate, and merged into `main` (`91054c2`).
- **Release dry runs.** `release.yml` was dispatched by hand (no publish):
  - [run 47196119313](https://github.com/hbmartin/FlowDelta/actions/runs/47196119313) on `main`: failed. musl declares no `renameat2`. Fixed in `a648eaf`.
  - [run 47202931342](https://github.com/hbmartin/FlowDelta/actions/runs/47202931342): failed. swift-argument-parser 0.5.0 imports only Glibc and does not compile against musl. Fixed in `0bca9e1`, which builds the release binaries with 1.8.2.
  - [run 47206014610](https://github.com/hbmartin/FlowDelta/actions/runs/47206014610) at `0bca9e1`: passed. Static x86_64 and aarch64 builds, the Linux and Alpine smoke tests, the macOS build and smoke test, the `macos-15` performance gate and `SHA256SUMS`.
- **PR #30** merged `a648eaf` alone (`main` `8db191c`). **PR #31** merged `b4c2317`: the ArgumentParser pin, P1, WU-3 and WU-1's first three rounds (`main` `2713f50`).
- **PR #32, at `f729592`** (the rest of WU-1, WU-2, P2 and this record; merged as `main` `b85e86d`):
  - **Release dry run** ([run 47377544277](https://github.com/hbmartin/FlowDelta/actions/runs/47377544277)): passed. That covers the first Linux build of P2's `pthread` code, and the static binaries' deep-nesting check on the runner and in Alpine, on x86_64 and aarch64.
  - **`Verify`:** every job passed except the macOS `test` job. There `swift test` passed, but the xcodebuild coverage run crashed once with SIGBUS, restarted, and failed the step. The same happened on `main` ([run 47380111314](https://github.com/hbmartin/FlowDelta/actions/runs/47380111314)), in `CallGraphDeepNestingTests` or the test after it.
  - **Cause (tests only).** `DeepNesting.onSmallStack`'s thread released its work closure only as it exited. When that came after the test had released the 5,000-level tree the closure captured, the thread freed the tree on its 512 KB stack, and freeing a tree recurses once per level. Freeing such a tree on a 512 KB thread crashes every time. Through the old helper, 100 calls crashed in 5 of 5 local runs.
  - **Fix (`6fe6529`).** The thread now lets go of the work and the result before it signals. `DeepNestingSupportTests` repeats the 100 calls. FlowDelta itself is not affected: it builds no tree deeper than 240 levels, and frees trees on 16 MB stacks.
  - **Coverage counters (`eb9b0cd`).** That run also showed `MatchedFlowDeltaBuilder.swift` swinging between 97.79% and 96.32%. Swift counted the `then` branch of the `if` expression that builds `FunctionDataFlowDelta` as 2⁴⁸ − 3 in one run and 0 in the other, though nearly every function takes it. As a statement it measures 97.81% in two runs, above its 97.69% floor.

## Final gate

### Final integration gate

The code was at `fb595d7`: `30dd57f`, which has every unit and review round, plus one coverage test. The same day, this Mac's load average was 20–40.

| Check | Result |
|---|---|
| Format (pinned SwiftFormat) | 0 files to format |
| Lint (SwiftLint `--strict`) | 0 violations |
| `swift test` (Reduce Motion on, this Mac) | 1,490 passed, 0 failed |
| UI bundle with Reduce Motion forced off | 220 of 220 |
| Extension, from a directory named `FlowDelta` | 5 tests pass; release build passes |
| `swift build -c release` | passes |
| xcodebuild coverage and `check_coverage.py` | 96.46% across 248 files; every floor met (see the ratchet below) |
| `check_determinism.sh --runs 4` | identical: `3af3d1d` `9819e6e2…ba506a6`, `c7a44c1` `d83cf834…2fb2606a` |
| Smoke matrix (fresh scratch repositories) | 123 of 123 |

**Acceptance cases:**
- `c7a44c1`: `lowerSwitch` has 0 added, 1 removed, 2 modified and 1 affected.
- `3af3d1d`: these are MODIFIED with tier `signature`:
  - `collectSyntax` (77%);
  - `steps(for:disambiguate:policy:)` (90%);
  - `choose(_:takeFocus:)` (81%).

  The two `steps` overloads whose signatures did not change match by `exactName`.

**`perf_gate.py --report-only`.** This Mac is not the budget machine; budgets are for `macos-15`. Every median is within budget:

| Range | `parseAndTriagePerFileMs` | `firstDeltaAfterTriageMs` | `firstFunctionDeltaMs` |
|---|---|---|---|
| `3af3d1d` | 18.4 / 200 | 9.8 / 250 | 264.2 / 1000 |
| `c5bb248..ba43e54` | 12.2 / 200 | 16.9 / 250 | 577.3 / 2000 |

The gate found one coverage regression. `MatchedFlowDeltaBuilder+Causality.swift` measured 98.79% against its 99.07% floor: the reordered-switch-clause path was reached only through an interdiff test. `SwitchCaseReorderTests` now covers it directly, and it fails with that path removed.

### Diagnostic stills

These were rendered after M14's still fixes and L2's routing (`30dd57f`). The first is the re-recorded reference snapshot; the others come from a temporary render test that was deleted afterwards.

| File | Size | Shows |
|---|---|---|
| `notes/artifacts/m4-reference-review.png` | 2560×1640 | the 1280×820 reference |
| `notes/artifacts/m4-review-collapsed.png` | 3200×2000 | Collapse Unchanged on `checkout(_:audit:)` |
| `notes/artifacts/m4-review-coverage-path.png` | 3200×2000 | Coverage on, with a path highlighted |
| `notes/artifacts/m4-before-after-target.png` | — | the full Before/After target graph |

Each was inspected at full resolution:
- **Clipping.** The graph opens on its leading edge, so both loop lanes and every left-hand node are visible. Nothing extends outside the document. Wider graphs continue past the pane's right edge, where you can scroll or use Fit. In the reference still, the data-dependency lanes start there.
- **Centred labels.** Every node label is centred, including two-line "via control" labels.
- **Nested back-edge lanes.** The two lanes nest without crossing each other's drops:
  - In Delta they run left.
  - In the Before/After target they run right, which avoids the early return's column. The target graph has 0 lane crossings.
  - In the Delta reference, each lane crosses the shared `if priority` drop once.
- **State cues.** Each state has a cue besides colour:
  - added: a `+` badge;
  - modified: a two-tone fill;
  - affected: a double ring;
  - removed: a dashed outline and `−`, plus dashed edges;
  - untested (with Coverage on): yellow pills.

  Dimmed nodes are opaque, and no edge shows through a dimmed label.
- **A collapsed summary.** The card reads "for …", with "5 nodes" inside it. Its accessibility label is "Collapsed: for loop, 5 unchanged nodes". Data dependencies run on their own dotted lanes, never along a control edge.
- **The gutter.** It shows `+`, `~` and `○` marks with change bars, and `!` beside untested lines when Coverage is on.

Earlier stills found these defects, all fixed before this set:
- **Left-edge clipping:** the initial scroll was set at an intermediate pane width.
- **Edges showing through dimmed nodes.**
- **Panes moving:** the panes shifted when Coverage or Paths was turned on.
- **Backticks** in the Paths pop-up.
- **Wrong source for removed functions:** they showed the target source.
- **An isolated Error Exit.**
- **A route that read as a false join:** `return 0 → Exit` in the target graph.
- **Crossing loop lanes.**
- **A data edge hidden under a control edge.**

swift-snapshot-testing 1.19.4 threw `-[NSConcreteValue CGRectValue]` instead of reporting a diff on any image mismatch under macOS 27. The package now pins exactly 1.19.7 (P1, `16ee2f4`), which reports the diff.

### Coverage floor ratchet

`check_coverage.py --record-improvements` ran on the final result bundle (96.46%). Each recorded floor was then set 0.10 points below the measured value, and never below the old floor.

The margin is there because this Mac runs with Reduce Motion on while CI runs with it off. Two local runs on nearly the same tree also differed by 0.02 points. Every floor rose:

| Floor | Before | After | Measured |
|---|---|---|---|
| overall | 95.82 | 96.36 | 96.46 |
| `FlowDeltaAnalyzer.swift` | 98.84 | 99.90 | 100.00 |
| `MatchedFlowDeltaBuilder+Causality.swift` | 99.07 | 99.50 | 99.60 |
| `MatchedFlowDeltaBuilder+Pairing.swift` | 98.56 | 98.98 | 99.08 |
| `MatchedFlowDeltaBuilder.swift` | 97.20 | 97.31 | 97.41 |
| `GitCLIRevisionProvider.swift` | 98.54 | 98.80 | 98.90 |
| `FlowDeltaReviewView.swift` | 98.53 | 98.67 | 98.77 |

Two floors were left unchanged on purpose:
- **Linux** (`coverage-baseline-linux.json`, 90.0): it can be raised only from a CI Linux run.
- **Performance budgets:** they are raised only from `macos-15` medians.

### Follow-up gate at `f87fd91`

The maintainer held 0.4.0 for the follow-ups: the call-graph fix (G2: WU-1, WU-2, WU-3), the UI fixes (P1), the deep-nesting crash (P2) and the release-build fixes. `notes/018` describes them. Every unit was reviewed until a round found nothing. The gate ran at `f87fd91`, which has all of them, at load average 7–9.

| Check | Result |
|---|---|
| Format (pinned SwiftFormat) | 0 files to format |
| Lint (SwiftLint `--strict`) | 0 violations |
| `swift test` (Reduce Motion on) | 1,647 passed, 0 failed: Analysis 598, Core 387, UI 225, Export 206, CLI 147, Git 46, Layout 38 |
| UI bundle with Reduce Motion forced off | 225 of 225 |
| Extension, from a directory named `FlowDelta` | 13 tests pass; release build passes |
| `swift build -c release` | passes |
| xcodebuild coverage and `check_coverage.py` | 96.76% across 264 files; every floor met |
| `check_determinism.sh --runs 4` | identical: `3af3d1d` `2b34f2bc…94002f9`, `c7a44c1` `30ab822c…3af336174` |
| `determinism_digests.sh` | `determinism-digests.txt` updated; the `c7a44c1` summary digest is unchanged |
| Smoke matrix (fresh scratch repositories) | 123 of 123 |

**Acceptance cases** (release build):
- `c7a44c1`: `lowerSwitch` has 0 added, 1 removed, 2 modified and 1 affected, with no classification. `--fail-on tangled --group-by-concern` exits 0.
- `3af3d1d`: `collectSyntax` (77%), `steps(for:disambiguate:policy:)` (90%) and `choose(_:takeFocus:)` (81%) are MODIFIED with tier `signature`. The summary is 27 added, 2 removed and 42 modified, as before.

**Concerns and call graph.** The nine reference commits keep their counts (1, 1, 1, 1, 3, 3, 4, 3, 9). A9 meanARI rose from 0.5219 to 0.5526, and tangledShare stayed 0.9167. `99b2584`'s stack plan has 3 slices and no edges, and only its 5 tests call `GraphAccessibilityReview.groups(of:)`. `notes/018` has the call-graph numbers.

**`perf_gate.py --report-only`.** Every median is within budget:

| Range | `parseAndTriagePerFileMs` | `firstDeltaAfterTriageMs` | `firstFunctionDeltaMs` |
|---|---|---|---|
| `3af3d1d` | 16.5 / 200 | 3.3 / 250 | 232.7 / 1000 |
| `c5bb248..ba43e54` | 12.7 / 200 | 6.9 / 250 | 586.2 / 2000 |

**Deep nesting.** Every CLI command, every export and each synchronous API runs at depth 238 on a 512 KB caller thread, in debug and release builds. A file nested 5,000 deep fails alone with exit 1. `release.yml` now checks this on the static musl binary.

**Coverage floors**, again 0.10 below the measurement and never lowered:

| Floor | Before | After | Measured |
|---|---|---|---|
| overall | 96.36 | 96.66 | 96.76 |
| `MatchedFlowDeltaBuilder+Pairing.swift` | 98.98 | 99.90 | 100.00 |
| `MatchedFlowDeltaBuilder.swift` | 97.31 | 97.69 | 97.79 |

The other four floors already sat 0.10 below their measurements.

## PR review follow-ups

The integration starts from `eff2867` (PR #33). The results above apply to the revisions named there. The items below require verification against the new release candidate.

| Review | Disposition at the start of integration | Candidate checks pending |
|---|---|---|
| #27 | G1 fixed the original `c7a44c1` stack and false tangled gate. Action validation and finish handling now define the exit-code contract. | Recheck the historical stack. Verify SARIF attribution and automatic generation, stale comment suppression and exit-code precedence. Cover optimized Swift autoclosures, exact Unicode literal edits, complex Python comparisons, noise-filtered paths, old terminal text, exact path edges, Explain revision/overload matching and distinct gutter markers. |
| #28 | The smoke helper now treats Git grep status 1 as no match. Later member work compares reads per receiver and counts qualified declaring types. | Retest receiver changes and nested types. Verify escaped Swift case names and contextual static calls, distinct diagnostic codes, embedded focus and the public reveal method, safe JavaScript `typeof` rewrites and observable computed keys, Swift autoclosure spellings and side-specific Explain text. |
| #29 | Full-path declaring type identity and per-receiver use deltas landed in later work. | Compile stack prefixes for inferred Swift property types and setters, typed TypeScript assignment targets, Go exported receivers and revision-specific factories. Exercise a real concern move. Verify route overlap, reciprocal routes, orthogonality, anchor stability, long Paths titles and caller-sized summary cards. |
| #30 | ArgumentParser's musl build failure was fixed in `0bca9e1`. Later static dry runs passed. | Check six machine-word syscall arguments, native Linux `linkat` fallback and late destination collisions. Run the static release and Alpine checks on both architectures. |
| #31 | Later source-call resolution addressed the historical `groups[key]` false-call case. | Verify that case with the CLI. Exercise IndexStore columns and preservation of source edges, Python return changes, Swift qualifiers and shorthand bindings, TypeScript aliases, ambient types, re-exports and `satisfies`, and base-side removal metadata. Check the four-argument call-edge initializer, off-main gutter frames and snapshot mismatch reporting. |
| #32 | PR #33 fixed the small-stack test teardown race and the coverage counter instability observed in CI. | Verify receiver annotations, full import paths, lexical Python imports, script namespace/default imports, Swift comment and module resolution, parameter bindings, side-specific aliases and factories, and member removals. Exercise direct failed-file regrouping, legacy report replay, forced thread-creation failure and bounded script import scanning. Repeat the small-stack and coverage checks. |

The integration branch's debug CLI passed a scratch `stack --move` run for Swift inferred property changes, aliased TypeScript field writes, exported Go receivers, and Python return changes. Each fixture produced two prefixes that built or ran and a final tree equal to the target. The Action shell harness passed 228 checks, including a shift between pull request head and merge lines. The separate IndexStore suite passed all 14 tests on macOS.

On macOS 27.2, the pre-fix PR #32 view and the integration view matched at 99.9820% with the same fixed 2× capture. Each matched the committed reference at approximately 97.56%, below the 99% threshold. The visible triage raster difference predates this integration on this host. The PNG comparator reports a normal mismatch with artifacts, and the reference remains available for the recording host. A real round-trip through an isolated named pasteboard also passed outside the managed sandbox. The actual VoiceOver rotor still needs a check on an interactive test host.

### Candidate verification

| Check | How to run or verify | Status |
|---|---|---|
| macOS and extension | Run `swift test`, `swift test -c release` and `swift build -c release`. Run `swift test --package-path Extensions/FlowDeltaIndexStore` and the extension's release build from a checkout named `FlowDelta`. | Pending |
| Focused regressions and native UI | Build and run the Swift, TypeScript and Go stack prefixes and the Python intermediate state. Exercise real compiler indexes and injected worker failures. Verify the native reference snapshot and pasteboard on a recording host, and inspect a fresh diagnostic still. Drive both Reduce Motion settings and verify that VoiceOver rotor navigation updates the selected node and source pane. | Pending |
| Style and coverage | Run the pinned SwiftFormat and strict SwiftLint commands in the README. Run macOS `xcodebuild` coverage as in Verify and check its result bundle with `scripts/check_coverage.py`. Check both Linux Verify jobs and their overall floor. | Pending |
| Release CLI and repeatability | Run the CLI smoke matrix, export goldens, Action script harness, full and summary determinism digests and performance report on the candidate release binary. Compare `--jobs 1` and concurrent output. Check the hosted cross-platform digest and the enforced `macos-15` performance gate. Run the 30-node layout timing check separately on an idle host and retain its existing budget. | Pending |
| Native Linux, Action and release packaging | Run the forced `linkat` fallback and late-collision checks on glibc and both static musl architectures. Use a same-repository PR to exercise the CodeQL uploader and verify its SARIF ID. Dispatch the candidate release dry run and check both static artifacts, native Linux and Alpine smoke, macOS arm64 and checksums. | Pending |
| Consumer | Run the exact-version consumer preflight in a local mirror. Repeat from a fresh consumer against the published tag after authorization. | Pending |

The local CLI checks below use an unused scratch directory and the candidate's release build.

```sh
repository=$(pwd)
gate_dir=$(mktemp -d)
binary="$(swift build -c release --show-bin-path)/flowdelta"
/bin/bash action/test.sh "$binary"
python3 -I scripts/test_perf_gate.py
/bin/bash notes/artifacts/m4-validation/scratch.sh "$gate_dir/repos" "$repository"
python3 -I notes/artifacts/m4-validation/smoke.py "$binary" "$repository" "$gate_dir/repos" "$gate_dir/smoke"
FLOWDELTA_BINARY="$binary" scripts/determinism_digests.sh "$gate_dir/determinism"
scripts/check_determinism.sh --runs 4 3af3d1d~1 3af3d1d c7a44c1~1 c7a44c1
python3 -I scripts/perf_gate.py --binary "$binary" --report-only
FLOWDELTA_VERIFY_NATIVE_SNAPSHOT=1 FLOWDELTA_M1_SCREENSHOT_PATH="$gate_dir/review.png" swift test --filter FlowDeltaReviewViewTests.testReviewViewMatchesNativeReferenceSnapshot
```

### Exact-version consumer

Before requesting tag approval, take the candidate's committed SHA and create a private local mirror. Put the semantic tag in that mirror.

```sh
candidate=$(git rev-parse HEAD)
consumer_dir=$(mktemp -d)
mirror="$consumer_dir/FlowDelta.git"
git clone --mirror "$(pwd)" "$mirror"
git --git-dir "$mirror" tag v0.4.0 "$candidate"
```

Create a clean Swift 6.2 executable package in a sibling directory with macOS 15 as its platform. In its manifest, use `.package(url: "file:///…/FlowDelta.git", exact: "0.4.0")`, replacing the URL with the mirror's absolute file URL. Add product dependencies on `FlowDeltaCore`, `FlowDeltaAnalysis`, `FlowDeltaGit`, `FlowDeltaExport`, `FlowDeltaLayout` and `FlowDeltaUI` from package `FlowDelta`. Import all six modules and construct `FlowDeltaAnalyzer`, `GitCLIRevisionProvider`, `FlowDeltaReportExporter`, `DominatorAnchoredLayout` and, on the main actor, `FlowDeltaReviewView`. Assert that `FlowDeltaVersion.current` is `0.4.0`. Run `swift package resolve`, `swift build` and `swift run` from that consumer. Confirm that its `Package.resolved` records FlowDelta version `0.4.0` at the candidate SHA.

After the maintainer authorizes and pushes `v0.4.0`, repeat in another clean consumer with `https://github.com/hbmartin/FlowDelta.git` as the package URL. Verify that the resolved commit equals the preflight candidate and that the consumer builds and runs. GitX adoption remains a separate integration.

## Open before tagging

- Record the final candidate SHA, the completed checks above and the local exact-pin consumer evidence. If merging changes the SHA, repeat the candidate checks at the merge commit.
- Once the candidate branch is available in `hbmartin/FlowDelta`, open or update the same-repository PR for Verify and Action CI. Dispatch `gh workflow run release.yml --repo hbmartin/FlowDelta --ref <candidate-branch>` and confirm the run's `headSha` equals the candidate. Its `workflow_dispatch` event skips publishing. [Earlier dry run at `f729592`](https://github.com/hbmartin/FlowDelta/actions/runs/47377544277)
- After those gates pass, obtain the maintainer's approval for the tag push. The tag build verifies its version, then publishes checksummed assets and provenance through the release environment. Record the real remote consumer result, download the three release archives and `SHA256SUMS`, verify their checksums and run `gh attestation verify <archive> --repo hbmartin/FlowDelta` for each archive.

## Accepted risks and deferrals

- **Heuristics.** Concern grouping and stack ordering are heuristic. G1 fixed defects 1 and 2, but member links rely on receivers and names, not on type checking:
  - A read through a variable that names no type misses an existing member whose signature changed. The fallback for such variables needs a member that is new or gone everywhere.
  - A variable named after a type it does not hold, such as `cart` for something other than a `Cart`, can link to that type.
  - Calls resolve by receiver, visibility and name, not by type checking (G2). A call through an untyped variable resolves only when one visible type declares the name and it is not a common library name, so some real calls stay external.
  - Member links and calls in TypeScript, JavaScript and Python need an import that names the type. Duck-typed readers that never import the definer lose links.
  - Path delta paths come from syntax and may be infeasible. Conflict findings are prompts, not verdicts.
- **Nesting limit.** Files nested deeper than 240 syntax levels are not analyzed; they report an error and exit 1. Only generated tables were found to nest that deep.
- **Gutter crash.** The one-off crash at `FlowSourceGutterView.swift:247` is unexplained. P1 cached the fonts it creates; capture a backtrace if it recurs.
- **Wall-clock tests under heavy load.** At load averages above 200, `testThirtyNodeLayoutMeetsSingleFrameBudgetAtP95` and `testFiveThousandRewrittenNodesClassifyQuickly` exceeded their bounds by up to 8%. The member-index ratio tests now time thread CPU, and these two could too.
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
