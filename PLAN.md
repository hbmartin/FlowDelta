# FlowDelta implementation plan

FlowDelta is a standalone Swift package and CLI that deterministically explains how a Git change alters program control flow. It is developed and released from `hbmartin/FlowDelta`; GitX is one future consumer and will exact-pin releases through the boundary described by GitX ADR 0007.

This file is the package-local implementation source of truth. `Proposal.md` and `docs/` retain the research record and longer product rationale.

## Product contract

Given a base revision and target revision, FlowDelta produces:

1. entity triage for added, removed, modified, moved, renamed, and unchanged declarations;
2. confidence-bearing syntax correspondence and insert/delete/update/move edits;
3. statement-level control-flow graphs for changed Swift, TypeScript/JavaScript, Python, Go, and Rust callables;
4. def-use deltas for every language, plus syntax-derived and optionally index-enriched call graphs;
5. a matched graph delta with added, removed, retained, modified, and basis-labeled affected nodes;
6. native AppKit review views and portable table, JSON, Mermaid, and Markdown artifacts, plus SARIF, affected-range, CodeQL and pull request comment exports;
7. review lenses over the same delta: changed execution paths, interdiffs between iterations, stack plans, conflict previews, coverage gaps and per-node explanations.

`affected` is always basis-labeled. M2 supports control and data context; since M4, control context follows control dependence rather than reachability. Call claims retain their provenance: syntax, the optional IndexStoreDB extension, or a SCIP index.

## Architecture

| Layer | Target | Responsibility |
| --- | --- | --- |
| Model | `FlowDeltaCore` | Report, delta and review-state values; graph analysis (dominators, control dependence, loops, regions); noise, walkthrough, coverage, path, explanation, stack, interdiff and conflict documents |
| Input | `FlowDeltaGit` | Pluggable `RevisionProvider` and `RevisionSpecProvider` (commits, ranges, index, working tree); default shell-free Git process provider |
| Parse | `FlowDeltaParse` | Exact-pinned tree-sitter grammars → normalized package-owned IR |
| Triage/match | `FlowDeltaMatch` | entity cascade and GumTree-style syntax mapping |
| Flow | `FlowDeltaFlow` | bounded statement-level CFG lowering with recorded synthesis roles, regions and kills; def-use from syntax |
| Enrichment | `FlowDeltaSCIP` | dependency-free SCIP index reader and call-graph enricher (Go, Rust and any other SCIP indexer) |
| Delta | `FlowDeltaAnalysis` | staged, lazy and concurrent revision orchestration, CFG/data projection, basis-labeled causality, rewrite noise, concern grouping, call graph, interdiff and conflict analysis |
| Layout | `FlowDeltaLayout` | deterministic layered layout: dominator-anchored ranks, long edges straightened into few columns, crossing reduction, per-gap route tracks and nested back-edge lanes |
| Present | `FlowDeltaUI` | AppKit, accessible layer-backed node views, Core Animation, highlighted source |
| Enrich | `Extensions/FlowDeltaIndexStore` | Separately resolved, optional IndexStoreDB-backed Swift call resolution |
| Interop | `FlowDeltaExport`, `flowdelta` | table/JSON (full and summary)/Mermaid/Markdown, SARIF, ranges, CodeQL extension, pull request comment, `--fail-on` gate; the CLI and its feature commands; a composite GitHub Action |

The pipeline escalates lazily from cheap triage to function analysis. Hard file, blob, syntax, node, and edge limits degrade the affected scope instead of taking down the whole report.

## Stable and matched identity

- IDs use package-owned deterministic hashing, never Swift's randomized `Hasher`.
- Revision-independent syntax IDs preserve unchanged positions across revisions.
- Entity matching runs exact overload-qualified name, changed signature (same kind, file, container and name), structural body hash, then token Dice ≥ 0.80. Ambiguous candidates solve an optimal assignment, and every order breaks ties by path, position and ID.
- Syntax matching runs top-down identical-subtree anchors by height, post-order bottom-up Dice, then sibling recovery: LCS on isomorphism and shape hashes, unique kinds, and order-preserving token alignment.
- Flow nodes pair by a ladder: entry and exit, reorders, projected syntax mappings, IDs, synthesized nodes by role and owner, then unique labels. Edges pair independently of hashing order.
- Flow correspondence projects syntax mappings; every heuristic mapping retains its confidence.
- Presentation and animation use matched delta IDs, so one graph—not two unrelated pictures—is the diff.

## Swift CFG scope

M1 lowers sequential statements, `if`/`else`, `guard`, `switch`, `for`, `while`, `repeat`, `do`/`catch`, `defer`, `return`, `throw`, `break`, `continue`, and conservative plain-`try` exception edges. `try?` and `try!` do not create speculative exceptional paths.

tree-sitter recovery stays visible as basic blocks. The known tree-sitter-swift 0.7.3 `defer` grammar gap is normalized from its unambiguous call-expression representation.

## Presentation contract

The native surface follows GitX ADR 0008 without integrating into GitX during M1:

- AppKit only; no SwiftUI or WebKit;
- `FDFlowDeltaReviewView`, `FDFlowGraphView`, and `FDFlowSourceView` are Objective-C-runtime-visible classes;
- `CAShapeLayer` edges and accessible, layer-backed node views;
- deterministic superimposed graph with five model states and four change colors;
- explicit staged fade → move → reveal animations;
- HighlightKit 0.3.0 source coloring, graph selection → UTF-16 source selection;
- forward control-slice focus;
- Snow Leopard-inspired hierarchy and control treatment.

GitX's third History **Flow** tab remains M2. GitX will use a thin app-target adapter and may inject an ObjectiveGit-backed revision provider. FlowDelta itself does not depend on ObjectiveGit.

## Milestones

### M0 — de-risk foundations (complete)

- Normalized Swift parsing, entity/matcher prototype, CFG lowering, layout, CALayer rendering, and staged transition.
- Twenty-entry hand-audit seed from `swift-syntax` and `swift-nio`.
- 30-node single-frame layout gate and diagnostic PNG.
- Evidence: `notes/002-m0-validation.md`.

### M1 — Swift-only MVP (complete)

- Commit in → triage → per-function matched CFG delta.
- Control-context `affected` with causality.
- Native review/source view, staged transitions, and forward slice.
- `flowdelta` table/JSON/Mermaid/Markdown output.
- Reference macOS app and real-history/snapshot corpus.
- Package-owned ≥90% coverage ratchet, pinned lint/format, and CI.

Evidence: `notes/006-m1-validation.md`.

The human review timing exercise is a follow-up dogfood metric, not a release gate.

### M2 — multi-language, data flow, and GitX (complete)

- TypeScript/JavaScript, Python, and Go CFG mappings.
- Swift and TypeScript/JavaScript def-use deltas, data-context affected state, and backward slices.
- Call-graph neighborhood and separately resolved optional IndexStoreDB enrichment.
- GitX History Flow tab through exact-pinned package and thin adapter.

Package evidence: `notes/009-m2-validation.md` and `notes/010-m2-release-boundary-correction.md`. GitX resolved the pushed exact 0.2.2 tag and passed its full consumer gate; that evidence is in GitX `notes/002-flowdelta-m2-validation.md`. Closeout: `notes/011-m2-closeout.md`.

### M3 — depth and polish (complete for 0.3.0)

- Walkthrough mode, remaining language binding rules, noise dial, concern grouping, MCP hooks, and iPad-ready core audit.

0.3.0 ships the walkthrough, Python and Go def-use binding rules, the noise dial and concern grouping, through the Core policies, the export options, the CLI flags and the native review view. Design: `notes/012-m3-design.md`. Implementation: `notes/013-m3-implementation.md`. Validation: `notes/014-m3-validation.md`. MCP hooks, the iPad-ready core audit and a dark palette for the review chrome are deferred beyond 0.3.0.

0.3.1 fixes the defects that the review of 0.3.0 found in noise, data flow, grouping, Git cancellation and the review view: `notes/015-0.3.1-review-fixes.md`.

0.3.2 fixes the defects that the review of 0.3.1 found: Swift `self.` and JSX text in noise, declaration headers and a type's literals in matching and grouping, Go block scopes and Python definition-time reads in data flow, and git that ignores SIGTERM: `notes/016-0.3.2-review-fixes.md`. GitX pins 0.3.2.

### M4 — correctness, reach and review lenses (0.4.0; release gate open)

- **Correctness.**
  - Signature-aware entity matching.
  - An indexed GumTree with sibling recovery.
  - Builder-recorded synthesis roles, regions and kills.
  - Header-only decisions.
  - Def-use from syntax leaves.
  - A node-pairing ladder that keeps unchanged joins.
  - Behavior-preserving rewrites as `.rewrite` noise.
  - `affected` through control dependence, with data mechanisms.
  - A 30-case delta-minimality suite with no pending cases.
  - Output that is byte-identical across processes.
- **Platform and interop.**
  - Linux builds and CI.
  - Batched Git loading and revision ranges, including the index and working tree.
  - A staged, lazy and concurrent analyzer with events.
  - A root CLI with `analyze` as the default.
  - SARIF, affected ranges, a CodeQL extension, scoped Mermaid and pull request comments.
  - `--fail-on` gates, colour and width, `--timings`, and summary JSON.
  - A composite GitHub Action, static release binaries and performance and determinism gates.
  - A separately resolved benchmark package.
- **Lenses and UI.**
  - Coverage gaps, path delta, interdiff, stack plans, conflict previews and explanations, as Core documents and as CLI commands.
  - Layered layout with waypoints and nested back-edge lanes.
  - An Okabe–Ito palette with a non-colour cue for every state.
  - A wider graph pane with zoom and Fit.
  - Collapse Unchanged, Paths and Coverage overlays, and a source change gutter.
  - Graph reading order, region groups and state rotors for assistive apps, an Explain popover, and a full Tab loop.

Design: `notes/017-m4-design.md`. Implementation: `notes/018-m4-implementation.md`. Validation: `notes/019-m4-validation.md`. The two `0.3.6` defects that motivated M4 are fixed:
- `c7a44c1`'s `lowerSwitch` now shows 0 added, 1 removed, 2 modified and 1 affected, with every join retained;
- `3af3d1d`'s changed signatures are MODIFIED through the `signature` tier.

Deferred beyond 0.4.0:
- MCP tools and agent context export;
- the LLM claim checker;
- a "since last reviewed" cache;
- interdiff, conflict and stack-editing UIs;
- hunk-level stack scripts;
- SMT path feasibility;
- full Brandes–Köpf layout;
- a gh-stack flavour;
- full Swift, TypeScript and JavaScript binding rules.

Compact JSON (about 4.6× smaller) is also deferred, because the goldens are pretty-printed. GitX adopts 0.4.0 separately.

### Rust, Go 0.25 and SCIP enrichment

- **Rust** is the sixth language, analyzed to Go's depth: tree-sitter-rust 0.24.2, entities, CFG, def-use, rewrite noise, call graph and member stacks. Crates and modules come from paths in Cargo's layout.
- **Go** moves to tree-sitter-go 0.25.0. Its `statement_list` wrapper is flattened during conversion, so Go trees, node IDs and output are unchanged. Generic instantiation calls such as `Pick[int](x)` now resolve.
- **SCIP.** `FlowDeltaSCIP` enriches call graphs from SCIP indexes of the target revision (`analyze --scip`, the Action's `scip` input). The merge it shares with the IndexStore extension moved to `FlowDeltaCore` as `IndexedCallMerge`.

Design: `notes/020-rust-go-design.md`.

## M1 release gate

- All tests pass in debug and release configurations.
- Real Git repository integration covers modification, rename, addition, deletion, spaces, invalid revision, and limits.
- Export and CLI artifacts are deterministic and parseable.
- Native reference snapshots pass and a current diagnostic still is attached; no screen recording is required.
- Pinned SwiftFormat and strict SwiftLint pass.
- Library line coverage is at least 90%, enforced and ratcheted by `scripts/check_coverage.py`.
- `0.1.0` is tagged only after the gate is green; consumers exact-pin that tag.

## M2 release gate

- Debug and release suites pass across all five supported languages; the separately resolved extension passes its real IndexStoreDB enrichment path.
- Real Git ingestion covers every supported extension, invalid UTF-8 metadata and blobs, revision failures, rename/add/delete, and limits.
- Delta, Before / After, Calls, forward-slice, backward-slice, and source synchronization interactions pass native AppKit tests.
- CLI table, JSON, Mermaid, and Markdown smoke artifacts are generated from real history and structurally checked.
- The pinned formatter and strict linter pass; library coverage stays above the ratcheted floor.
- A current native diagnostic still is inspected; no screen recording is required.
- The corrected `0.2.2` (superseding `0.2.1`; see `notes/010-m2-release-boundary-correction.md`) is tagged only after root, extension, and clean exact-pin consumer gates are green; GitX then replaces its local `../FlowDelta` development override with the exact remote pin.

## M3 release gate

- Debug and release suites pass, including the separately resolved extension.
- Default export output stays byte-for-byte identical to the golden files; each new option is covered.
- The noise dial, concern grouping, the tangled banner and the walkthrough pass native AppKit tests, and the review view stays legible inside a Dark Mode host.
- A release CLI smoke run covers `--noise`, `--group-by-concern` and `--walkthrough` across every format on real Swift and Python history, and its JSON parses.
- The pinned formatter and strict linter pass; library coverage and every tracked file stay above the ratcheted floors.
- A current native diagnostic still is inspected; no screen recording is required.
- `0.3.0` is tagged only after the root, extension and clean exact-pin consumer gates are green.

## M4 release gate

- **Suites.** Debug and release suites pass on macOS, the separately resolved extension passes, and the Linux job passes on x86_64 and arm64.
- **Goldens.** Default table, Mermaid and Markdown output stays byte-identical to the 0.3 goldens. The full JSON, summary JSON and SARIF goldens pass.
- **Minimality.** The delta-minimality suite has no pending cases and no spurious or missed nodes. On the release CLI:
  - `flowdelta --format mermaid c7a44c1~1 c7a44c1` shows `lowerSwitch` with 0 added, 1 removed, 2 modified and 1 affected (data), every "after for" join retained and no classification;
  - `flowdelta 3af3d1d~1 3af3d1d` shows `collectSyntax`, `steps` and `choose` MODIFIED with tier `signature`, while the new overloads stay ADDED.
- **Determinism.** JSON is byte-identical across separate processes (`scripts/check_determinism.sh`), between `--jobs 1` and concurrent analysis, and between macOS and Linux (the `determinism` job).
- **Performance.** Release timings meet `scripts/perf-budget.json` on `macos-15`: under 200 ms per file to parse and triage, under 1 s to the first delta for the 14-file range, and under 2 s for the 46-file range. `release.yml` enforces them.
- **CLI smoke matrix.** A release run on real history covers:
  - every new flag, format and subcommand;
  - `--staged` and `--worktree` in a scratch clone;
  - `stack --script` run in a temporary clone.

  Every JSON output parses, SARIF is checked structurally against 2.1.0, and the coverage dogfood runs on FlowDelta's own lcov.
- **Distribution.** The Action passes `action-test.yml` on a same-repository pull request, including a real SARIF upload from the analyzed commit. The default action skips stale PR comments, and the native Linux file-installation tests cover fallback and late destination collisions. The release candidate passes a `release.yml` dry run.
- **Native UI.**
  - AppKit tests cover every new control, the accessibility rotors and the Explain popover, with Reduce Motion on and off.
  - The reference snapshot is re-recorded deliberately, and a current diagnostic still, `notes/artifacts/m4-reference-review.png`, is inspected. No screen recording is required.
- **Style and coverage.** The pinned formatter and strict linter pass. Library coverage and every tracked file stay above the ratcheted floors, on macOS and on Linux.
- **Records.** `notes/018` and `notes/019` record the milestone, and README and this plan are current.
- **Tagging.** Before asking for the maintainer's go-ahead, verify the exact candidate with the root and extension gates, a release dry run and the clean exact-`0.4.0` consumer gate in a disposable local Git mirror. After the authorized tag is pushed, rerun the consumer from a fresh package against the real GitHub URL and verify that it resolves the same commit.

Status at `6318736`: the acceptance cases, determinism, performance, CLI smoke matrix, coverage dogfood and package gate pass (`notes/019`). M14 then merged (`5c8c708`); its reference snapshot was re-recorded for the zoom buttons.

At `bef6581`, PR #27's CI passed in full: macOS tests, both Linux jobs, determinism on each platform and across platforms, the Action built from source, and performance. G1 fixed the two defects validation found, and at `5b1cb92` determinism and the smoke matrix pass again with G1's new outputs.

The earlier integration results and release dry runs are recorded in [M4 validation](notes/019-m4-validation.md). The [PR #27–#32 follow-up matrix](notes/019-m4-validation.md#pr-review-follow-ups) tracks candidate verification, including the diagnostic still, coverage floors, hosted checks and exact-pin consumer. Every result used for tagging must identify the candidate commit.

## Constraints and accepted risks

- Swift 6.2 and SwiftPM. macOS 15+ on arm64 for everything; since M4, also Linux on x86_64 and arm64 for the CLI and every library except `FlowDeltaUI`. Git 2.30+ at run time.
- No JavaScript runtime, server, telemetry, SwiftUI, WebKit, ObjectiveGit, SwiftSyntax, IndexStoreDB, or ELK dependency in M1.
- AST matching is heuristic; confidence is never hidden.
- Generated/very large inputs are bounded and diagnostically skipped.
- FlowDelta is LGPL-3.0. Combining it with GPLv2-only GitX is formally incompatible according to the FSF and is a knowingly accepted embedder decision documented in both repositories.
