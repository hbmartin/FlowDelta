# M4 design record

Started 2026-12-02 from FlowDelta `0.3.6` (`origin/main` at `4c18584`) on the integration branch `claude/m4`. M4 ships as `0.4.0`, in one milestone with one release gate.

## Why

Running `flowdelta` over its own history found two defects in the headline feature, the matched flow delta with basis-labeled `affected` nodes:

- **Join churn.** `c7a44c1` inlines one local in `GenericControlFlowBuilder.lowerSwitch` (four changed lines). On `0.3.6` its delta is 4 added, 5 removed, 1 modified and 2 affected nodes, classified "error path added, loop changed". Six of the nine added/removed nodes are the three loops' "after for" joins, each shown removed and re-added although no loop header changed. (`0.3.4` also marked 12 nodes affected; the `0.3.5` loop-dependency fixes removed most of those.)
- **Signature changes.** In `3af3d1d` a method whose parameter list grew, such as `FlowNoiseClassifier.collectSyntax`, shows as REMOVED plus ADDED, so its review loses the matched flow delta. `0.3.6` summarizes the revision as 32 added, 3 removed, 41 modified, 0 moved, 2 renamed.

A research pass over related tools and the 2022–2026 literature supplied the rest of the scope: Linux and CI distribution, SARIF and other exports for other analyzers, faster and streamed analysis, and new review lenses (path delta, interdiff, stack plans, coverage gaps, explain, conflict preview, region collapse).

## Baseline evidence (`0.3.6`, release build, Apple silicon)

| Measure | Value |
| --- | --- |
| `3af3d1d~1..3af3d1d` (14 Swift files) | 2.7–3.1 s |
| `c5bb248..ba43e54` (46 Swift files) | 7.7–10.3 s |
| `c7a44c1~1..c7a44c1` JSON size | 55 MB (full sources and syntax trees per file) |
| JSON byte-identical across runs | **No.** `3af3d1d~1..3af3d1d` gives a different SHA every run; node states flip between `retained` and `modified`. |

The run-to-run difference is a determinism defect: `EntityMatcher` breaks ties in `Dictionary.values` order, and `MatchedFlowDeltaBuilder` picks a compatible edge with `unmatchedNew.values.first`. The existing determinism test analyzes twice in one process, where the hash seed is shared, so it cannot see this. M4 fixes it and tests across processes.

## Root causes

- Synthetic nodes (`syntheticNode(role:near:label:)` in both builders) carry no `syntaxIDs`, so GumTree mappings cannot be projected onto them. The unique-label fallback skips them when a function has more than one join with the same label.
- The Swift `switch` decision, `switch_entry` and catch clauses compare and read their whole construct, not their header.
- Control `affected` is forward reachability from a changed condition, not control dependence.
- Swift, TypeScript and JavaScript def-use reads regular expressions over node text: argument labels count as uses and join labels are read as text.
- `GumTreeMatcher` aligns children only when each kind is unique on both sides, visits bottom-up tallest-first, is greedy throughout, and recomputes heights and digests on every comparison.
- `EntityMatcher` has no tier for the same declaration with a changed signature, and labels any qualified-name difference `renamed`.
- The `.rewrite` noise level is never produced, and `maximumSyntaxNodesPerEntity` is never enforced.

## Decisions

1. **Graph analysis in Core.** `Sources/FlowDeltaCore/GraphAnalysis/` holds an adjacency index, dominator and post-dominator trees (Cooper–Harvey–Kennedy; post-dominators use a virtual sink over exit, error exit and dead ends), control dependence (Ferrante–Ottenstein–Warren), a loop forest and region analysis. It uses only the standard library, so Layout, UI, Flow and Analysis share it. Builders record single-entry regions as they lower compound statements; a hammock fallback covers older reports.
2. **Additive model changes.** New fields are optional: `FlowNode.synthesis`, `ControlFlowGraph.regions`, `CausalityLink.symbol` and `.mechanism` (a string-backed struct, so new mechanisms stay decodable), `DataFlowGraph.kills`, `FlowNodeDelta.overwrittenDefinitions` and `SourceEntity.containerPath`. The one new enum case is `MatchTier.signature`; JSON gains `schemaVersion: 1`, and a `0.3.x` binary cannot decode a `0.4` report that uses the new tier.
3. **Stable default output.** The default table, Mermaid and Markdown output of the library stays byte-identical to the goldens. Only the CLI hides unchanged rows by default (`--show-unchanged` restores them). Pinned Mermaid frontmatter appears only in the new scoped mode. `FlowDeltaExportFormat` gains no cases, because hosts switch over it; new formats are separate exporters.
4. **Features as documents.** Paths, interdiff, stack plans, conflicts, coverage and explanations are separate Codable documents, or opt-in JSON `appendices`. `RevisionFlowDeltaReport` does not grow for them.
5. **Concurrency by a new name.** `analyzeConcurrently(...)` and `analysisEvents(for:)` sit beside the synchronous `analyze`; an `async` overload would capture existing call sites. Parallel results merge in input order.
6. **Linux without new dependencies.** OSLog and CoreGraphics imports are conditional, a package `FlowDeltaLogger` stands in for `os.Logger` (writing to standard error only when `FLOWDELTA_LOG` is set), a pure-Swift SHA-256 replaces CryptoKit, and the UI targets are macOS-only in the manifest.
7. **ArgumentParser stays on the GitX-compatible range.** The CLI becomes a root command whose default subcommand is `analyze`, so `flowdelta A B` keeps working; `flowdelta analyze <rev>` disambiguates a revision that shares a subcommand's name.
8. **Exit codes.** 0 success, 1 error, 2 a `--fail-on` gate tripped (after every output is written), 64 usage.
9. **AppKit review.** Paths, coverage and region collapse are overlays on the Delta presentation, not new `FlowReviewPresentation` cases. Presentation segments map through a `segmentIndex` instead of raw values. `FlowReviewPreferenceChange` and `FlowNodeCommand` gain cases at their end; hosts that switch over them exhaustively must add the cases.

Out of scope: MCP tools and agent context export, an LLM claim checker, a "since last reviewed" cache, interdiff/conflict/stack editing UI, hunk-level stack scripts, path feasibility solving, and GitX adoption (GitX pins `0.4.0` separately).

## Wave 0 (this commit)

Behavior-neutral preparation so the parallel units start from disjoint files:

- `import OSLog` is conditional in the 17 non-UI files that log, and `Sources/FlowDeltaCore/Logging.swift` supplies `Logger` where OSLog is missing.
- `import CoreGraphics` is conditional in the three Layout files; `GraphNavigator.swift` imports Foundation, which provides the CoreGraphics geometry types on Linux.
- `MatchedFlowDeltaBuilder` is split into the builder, `+Pairing` (node pairing) and `+Causality` (node deltas and causality), because the pairing and causality work are separate units.
- `UnifiedDiffParser` moves from FlowDeltaGit to FlowDeltaCore so the stack planner, conflict preview and source gutter can use it. Hosts that named it through `import FlowDeltaGit` import FlowDeltaCore instead.

## Units and waves

Each unit is one implementation agent in its own worktree, owning a disjoint set of files, starting from a failing test. The integrator merges a wave in order, runs the full gate and a code review, and only then starts the next wave.

| Wave | Units |
| --- | --- |
| 1a | A1 models and graph analysis · A2 entity matching · A3 GumTree · B1 Linux · B2 Git and revision specs |
| 1b | A4 minimality suite · B3 export foundations · M1 coverage core · M2 stack plan · M4 layout v2 |
| 2 | A5 builders and header facts · A6 node pairing · B4 analyzer pipeline · B5 CLI scaffold · B6 interop exports |
| 3 | A7 noise and rewrites · A8 control-dependence causality · M3 interdiff · M5 path delta · M6 conflict preview |
| 4 | UI scaffold, then M7 rendering and palette · M8 review chrome · M10 explain · A9 benchmarks · B7 CLI wiring |
| 5 | M9 region collapse · M11 overlays and gutter · M13 feature CLI · B8 distribution |
| 6 | M14 accessibility and explain UI, then the release gate |

## Acceptance for the two defects

- `c7a44c1`: `lowerSwitch` shows 0 added, 1 removed (`let label`), 2 modified and 1 affected (`caseNodes.append`, data); every "after for" join is retained and no classification is reported.
- `3af3d1d`: `collectSyntax`, `FlowWalkthrough.steps` and `FlowGraphView.choose` are MODIFIED through the `signature` tier; overloads that are genuinely new stay ADDED.
- A statement after an `if` whose condition changed is not affected; a statement after an early return added under an unchanged `if` is.
- The same revision pair gives byte-identical JSON across processes and across macOS and Linux.

## Release gate

- Debug and release suites pass on macOS, the separately resolved extension passes, and the Linux job passes on x86_64 and arm64.
- Default table, Mermaid and Markdown output matches the goldens byte for byte; the new JSON and SARIF goldens pass.
- The delta-minimality suite has no pending cases, no spurious and no missed nodes.
- Release timings meet the Proposal budgets (under 200 ms per file for parse and triage, under 1 s to the first delta) or the shortfall is recorded with its cause.
- The CLI smoke matrix covers every new flag and subcommand on real history; the Action passes on a pull request; the release workflow passes a dry run.
- Native AppKit tests cover every new control; the reference snapshot is re-recorded deliberately and a current diagnostic still is inspected.
- The pinned formatter and strict linter pass; coverage stays above the ratcheted floors.
- `0.4.0` is tagged only after the root, extension and clean exact-pin consumer gates are green.
