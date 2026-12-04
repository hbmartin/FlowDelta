# M4 implementation record

Date: 2026-12-02. M14, G1, G2, the review fixes and the still fixes were added on 2026-12-03.

M4 ships as `0.4.0`. It was built against the design in `notes/017-m4-design.md`, on the integration branch `claude/m4` (merged to `main` as PRs #23 and #24) and then on `claude/m4-next`. Milestone validation follows in `notes/019-m4-validation.md`.

## How it was built

- **Units in waves.** Thirty units ran in seven waves (0, 1a, 1b, 2, 3, 4, 5, 6), as `notes/017` lists. Each unit worked in its own Git worktree on a branch `claude/m4-<unit>` and owned a disjoint set of files. It started each behavior from a failing test. The integrator merged each unit with `--no-ff` after a code review, sent review findings back to the unit, merged the fixes as a separate merge, and ran the full gate before starting the next wave.
- **Pull requests.**
  - PR #23 (waves 1a–4) and PR #24 merged `claude/m4` into `main` (`836b0e3`). CI passed there on macOS (Xcode 26.0, Swift 6.2) and on both Linux jobs.
  - PR #25, from a separate Codex session, fixed review findings on PR #23 and merged into `claude/m4` before PR #24.
  - Wave 5 was then merged on `claude/m4-next`, at `6318736`; the size figures below are measured there. Wave 6 then merged M14 (`5c8c708`) and this record (`38d8199`).
  - PR #27 merged `claude/m4-next` into `main` at `bef6581`. PR #28 continues from there with:
    - G1's precision rounds;
    - L2;
    - M14's still fixes;
    - the PR #27 review fixes.
- **Size.** From `0.3.6` (`4c18584`) to `6318736` there are 265 non-merge commits. They change 579 files, adding 83,112 lines and removing 2,762. `Sources/` gains 33,586 lines and loses 2,486 across 244 files. `Tests/` gains 41,380 lines across 265 files.
- **Toolchain.** This Mac builds with Swift 6.4.2; CI builds with Swift 6.2. Swift 6.2 rejected a local `width` declared after a closure that calls the method `width(of:)` in the same scope ("circular reference", `d4a4db7`). Every later brief required code that compiles on 6.2.

## Wave 0

`5a96f39` prepared the parallel work without changing behavior:

- `OSLog` and `CoreGraphics` are imported only where they exist. A package `FlowDeltaLogger` stands in for `os.Logger` and writes to standard error only when `FLOWDELTA_LOG` is set.
- `MatchedFlowDeltaBuilder` is split into the builder, `+Pairing` and `+Causality`, each with its own coverage floor.
- `UnifiedDiffParser` moves from `FlowDeltaGit` to `FlowDeltaCore`.

## Correctness core (A1–A9)

### A1: models and graph analysis (`9c44ea2`)

- New optional model fields: `FlowNode.synthesis`, `ControlFlowGraph.regions`, `CausalityLink.symbol` and `.mechanism`, `DataFlowGraph.kills`, `FlowNodeDelta.overwrittenDefinitions` and `SourceEntity.containerPath`. `CausalityLink.mechanism` is a string-backed struct, so mechanisms added later still decode.
- `Sources/FlowDeltaCore/GraphAnalysis/` holds:
  - an adjacency index;
  - dominator and post-dominator trees (Cooper–Harvey–Kennedy). Post-dominators use a virtual sink over the exit, the error exit and dead ends;
  - control dependence (Ferrante–Ottenstein–Warren);
  - a loop forest;
  - region analysis, with a hammock fallback for reports from before 0.4.
- Implicit exception edges are left out of post-dominance and control dependence. A loop header controls itself.
- `isStructural` replaces the old "synthetic" checks at every call site. As a result (`5529ba6`), walkthroughs and review edge endpoints skip builder-synthesized joins instead of narrating them as added or removed statements.

### A2: entity matching (`6ce748b`; review `7d06fbf`)

- **Signature tier.** A new `MatchTier.signature`, between `exactName` and `structuralHash`, pairs declarations with the same kind, file, container and name whose parameter clauses differ.
  - It weighs body tokens 0.5, parameter labels 0.3 and rank 0.2.
  - A lone candidate needs a shared parameter label or most of the body. Several candidates solve an assignment above a 0.35 floor.
  - Exact names go first, so a new overload whose old sibling remains stays ADDED.
- **Ties.** Ambiguous exact-name, structural-hash and fuzzy-token candidates solve an optimal assignment (Kuhn–Munkres, at most 64 per component) instead of taking `Dictionary` order. Every order comes from path, start and ID.
- **Small bodies.** Structural hashes and fuzzy tokens pair bodies under 12 tokens only within one container.
- **Renames.** A pair is `renamed` only when its name or container differs. A changed parameter clause in place is `modified`.
- **Fixed on the way.** Entities no longer vanish from the triage when the greedy pass took one side of a pair.
- **Review fixes.**
  - A Go receiver with two or more type arguments, such as `(m *Map[K, V])`, was split on whitespace into `V]`, so methods of `Map[K, V]` and `Cache[K, V]` could pair. The receiver now comes from the syntax: the qualified name reads `*Map[K, V].Get(...)` and the container is `Map`.
  - Mutual best matches are kept before solving an assignment.

### A3: GumTree (`cd0f604`; digest fixes `f8622de`, `bcfb5a2`)

- **Tree index.** A precomputed index holds each tree's post-order, heights, isomorphism and shape hashes, and token bags.
- **Matching.** Matching runs top-down by height, and resolves ambiguous groups by their parents' Dice. The bottom-up phase runs in post-order.
- **Sibling recovery.** Unmatched siblings are aligned by four methods in turn: LCS on isomorphism hashes, LCS on shape hashes, a unique-kind histogram, and an order-preserving token-Dice alignment that tolerates unequal sibling counts.
- **Uncovered text.** Structural digests and GumTree now read the source text that no child covers (`f8622de`). Before this, Python `return "Hello\n"` → `return "Bye\n"` was reported unchanged. The review of that fix (`bcfb5a2`) keeps these digests to what each language reads:
  - Swift `;` separators;
  - self-documenting f-strings (`f"{v=}"`);
  - updates between a leaf and an inner node;
  - CRLF inside literals.

### A4: delta-minimality suite (`2b56e7e`)

- **Cases.** `Tests/FlowDeltaAnalysisTests/Fixtures/Minimality/` holds 30 cases:
  - four from FlowDelta's own `3af3d1d` (including a new-overload negative) and one from `c7a44c1`;
  - refactor, cosmetic and behavior changes in Swift, TypeScript, JavaScript, Python and Go.
- **Contract.** Each case pins its entity changes and node states. Spurious and missed counts must both be zero. A case marked `pending: [unit]` only reported until that unit cleared it. All 30 cases have `pending: []`.
- **Determinism.** Shuffled-input tests check that presentation order does not change an analysis. `scripts/check_determinism.sh` compares JSON across separate processes. `7b3d674` checks every minimality case for concurrent determinism.

### A5: builders and header facts (`ae2f381`; review `15e8a46`; follow-ups `5923add`, `726295c`)

- **Synthesized nodes.** Each one records a role and its owning statement. The roles are `loop-exit`, `loop-body`, `switch-join`, `do-join`, `try-entry`, `try-join`, `catch-dispatch`, `exception-group-gate`, `finally-entry` and `defer-copy`.
- **Header-only decisions.** Decision, case and catch nodes compare and read only their header (`FlowHeaderSyntax.roots`). Labels change to the header text for Swift `if`/`guard`/`while`, and Go `if`/`switch` labels include their initializer.
- **Def-use from syntax.** Swift, TypeScript and JavaScript def-use come from identifier leaves (`SyntaxLexicalFacts`), not regular expressions. Argument labels, navigation suffixes, member properties and object keys are not uses. This removes the false data edge `c7a44c1` showed, where the argument label `label:` read as a use of the removed `let label`.
- **Kills and regions.** Kills are recorded for locals. A region is recorded for every `if`, `guard`, loop, `switch`, `do` and `try`.
- **Comments.** Swift block comments are no longer statements.
- **Review and follow-up fixes:**
  - C-style loop headers, nested captures, conditional writes, locals declared without values, and Go headers;
  - defer copies told apart by the source and label of their incoming edge;
  - decision headers end at their first body;
  - Go `select` cases have one owner;
  - every Swift `do` statement is entered through its own node;
  - TypeScript signatures without a body read nothing.

### A6: node pairing (`003997d`; review `7fbbf2e`; follow-ups `96f1c35`, `b2ca2c8`)

- **Pairing ladder.** Nodes pair in this order:
  1. entry and exit;
  2. reorders;
  3. GumTree projection, including header descendants. Ambiguous candidates go to an assignment.
  4. ID equality, unless something contradicts it;
  5. structural nodes, when their roles are equal and their owners map;
  6. the unique-label fallback.
- **Joins.** This ladder keeps `c7a44c1`'s "after for" joins retained.
- **Edges.** Control and data edges pair by minimum ID, not by `unmatchedNew.values.first`. This fixes the cross-process nondeterminism `0.3.6` showed on `3af3d1d`.
- **Descendant projection.** It requires Dice ≥ 0.5 and a mapped identifier or literal.
- **Review fixes.** Projection is class-based, defer copies pair through their exits, owners get only their own header, and duplicate IDs are handled safely.
- **Follow-ups.**
  - Defer copies also pair by their incoming edge's label.
  - A decision pairs through the statement it heads when GumTree maps that statement. So `switch x` → `switch (x)`, and `if a > 0` → `if list.isEmpty && ready()`, each give one modified condition (`7045390`). Before, they gave a removed and an added condition that also counted as a branch added and a branch removed.

### A7: noise and rewrites (`9f7f8de`; follow-up `9b1d615`; review `7bae5c0`)

- **Header-only noise.** Noise for `switch`, `case` and `catch` compares only their headers. Redundant parentheses around a header are optional syntax.
- **Rewrites.** `FlowRewriteClassifier` produces `.rewrite`, which no earlier version did. It recognizes:
  - compound assignment and its expansion (not in Python);
  - commuted comparisons;
  - consistent local renames, where `LocalRenameMap` keeps the data edges;
  - inlining or extracting a pure, single-use local.

  `noiseLevel(of:)` accepts the nodes and edges such a rewrite adds or reroutes.
- **Review fixes:**
  - inline and extract apply only to uses that read the local unconditionally, at the same moment;
  - compound values must be pure in Swift and Go;
  - Python comparisons are no longer commuted;
  - names and literals compare as each language reads them;
  - Python `del` is a write;
  - data edges pair by their symbols read through renames;
  - a statement a rewrite adds or removes counts as unchanged in classifications.
- **Runtime effects.** PR #25 (`738f077`) keeps runtime effects and control order visible. A script callee substitution, such as `const h = onClick; h(e)` → `onClick(e)`, is no longer a rewrite, and script member reads are effects.
- **Changed assertions.** `FlowNoiseClassifierTests` now expects `sum += 1` and `if sum == limit` to be `.rewrite`.

### A8: control-dependence causality (`dbc2f72`; review `cb843e2`; `8c59a18`)

- **Rule R1.** A retained, non-structural node is affected through control when it is transitively control-dependent on a changed condition, case or catch that is not noise. Implicit `try` edges are not branches.
- **Rule R2.** A node is affected as `controlContext` when the decisions and branches that directly control it differ between the two sides. Its causes are the changed statements on its controllers' other branches, with jumps preferred.

  Before, control `affected` was forward reachability from a changed condition. Now a statement after an `if` whose condition changed is not affected, and a statement after an early return added under an unchanged `if` is.
- **Data links.** They carry a `symbol` and a `mechanism`:
  - `definitionChanged` for a retained definition;
  - `dependencyAdded` and `dependencyRemoved`;
  - `dependencyChanged` for a modified definition.

  `overwrittenDefinitions` comes from kills.
- **Classifications.** Only real control changes are classified:
  - `loopChanged` needs a header or back-edge change;
  - `errorPathAdded` needs a new throw edge.
- **Dependence slice.** New API: `FunctionFlowDelta.dependenceSlice(from:direction:limit:)`.
- **Review fixes:**
  - clauses are decided in order;
  - a single-clause `catch` gets an unmatched path;
  - control context is normalized by arm and carried down transitively;
  - loops and error paths are classified by real graph shapes;
  - only a rewrite can explain away a changed data edge.
- **Replaced conditions.** `8c59a18` tests that a replaced condition is a condition change only beside a shared anchor.

### A9: benchmarks (`9b251d4`; review `c03f5da`)

- **Package.** `Benchmarks/FlowDeltaBench` is resolved separately from FlowDelta, and only it uses swift-crypto. Its `flowdelta-bench` command has `fetch`, `run`, `compare` and `determinism` subcommands. `fetch` refuses to run without `--allow-network` and checks a manifest that pins each dataset's URL, SHA-256 and license. Nothing fetched is executed.
- **Datasets.**
  - Active: ChangeGuard (noise safety), CoRe (dependence F1), PyRef (refactorings) and `flowdelta-tangles` (concern ARI on 12 synthetic tangles of this repository's commits).
  - Stubs: AtomicCommitBench, RefDiff JS and GumTree pairs.
- **Workflow.** `.github/workflows/benchmarks.yml` runs weekly, or by hand.
- **Review fixes.**
  - Runs fail on failures, broken limits and empty runs.
  - Tar listings are strict, and `compare` works per dataset.
  - The workflow is hardened: no persisted credentials, and the Linux image is pinned by digest.
  - PR #25 scores CoRe definitions by binding, reports unresolved pairs, and requires named endpoints.

## Platform, performance, CLI and interop (B1–B8)

### B1: Linux (`b59b989`; `84beb81`)

- The AppKit targets build only on macOS. A pure-Swift SHA-256 replaces CryptoKit. Loop and hunk headers are sliced by UTF-16 offset without `NSString`.
- The `linux` job in `verify.yml` builds and tests on `swift:6.2-noble`, on both x86_64 and arm64. It checks overall coverage from llvm-cov JSON against `scripts/coverage-baseline-linux.json` (90.0 until it is ratcheted), and smoke-tests the CLI.
- PR #25 fixed two Linux failures in Git output draining (`4147620`, `91bc7e3`):
  - a libdispatch crash at teardown;
  - Git helper cancellation, and worktree paths that are not regular files.

### B2: Git and revision specs (`07752b3`; review `5eebe1a`)

- **Provider.** The Git provider is split into four parts:
  - `GitProcess`, which waits through a termination handler instead of blocking;
  - `GitRawDiff` (`diff --raw -z`), which skips gitlinks;
  - `GitObjectBatch`, one `cat-file --batch` with its input and output drained concurrently;
  - `WorkingTreeReader`.

  Unified `-U0` diffs run in parallel, at most 8 at a time. Every revision goes after `--end-of-options`, so git 2.30 or later is required.
- **Revision specs.** `RevisionSpec` and `RevisionEndpoint` in Core describe commit, merge-base, index and working-tree sides, and parse `A..B` and `A...B`. `RevisionSpecProvider` refines `RevisionProvider`, so GitX's own providers are unaffected.
- **Finding git.** The package initializer finds git through `FLOWDELTA_GIT` and then `PATH`. The public initializer still defaults to `/usr/bin/git`.
- **Review fixes.** Diffs run from the top level with literal pathspecs, raw diffs are used throughout, and Git errors are clearer. An invalid decoded spec is reported as corrupted data.

### B3: export foundations (`85c29cb`; review `abedac3`; `72b1566`)

- **Tables.**
  - `DisplayWidth` measures terminal width per grapheme cluster and handles East Asian Wide characters. `TextTable` and `TerminalStyle` build on it.
  - `FlowDeltaExportOptions.listsUnchangedEntities` defaults to `true` in the library, so the default exports stay byte-identical to the goldens.
  - Width limits truncate the PATH column first, then ENTITY. Colour is applied after padding.
- **Other formats.** Markdown code spans go through `FlowWalkthrough.code`. Mermaid escapes `<` and `>`. Both JSON shapes declare `schemaVersion: 1`.
- **Gate.** `FlowDeltaGate` adds the conditions `added`, `removed`, `modified`, `affected`, `behavioral`, `tangled` and `any`.
- **Review fixes:**
  - the behavioral gate counts changes outside function bodies;
  - non-positive widths are ignored;
  - control characters are escaped in tables;
  - only invisible format characters have zero width;
  - JSON that declares a newer schema version is rejected;
  - newlines are written as spaces, and an empty label as a placeholder span.

  The M10 review later added escapes for bidirectional formatting controls.

### B4: analyzer pipeline (`6dfefa0`; review `a52ce1e`)

- **Pipeline.** The serial and concurrent paths share the same stage functions.
- **Lazy flow.** Flow graphs and def-use are built only for changed callables. This was the largest speedup.
- **Limits.** `maximumSyntaxNodesPerEntity` is enforced, reporting `resourceLimit`.
- **Concurrency.** Work runs in bounded task groups and merges in input order. The call graph is built alongside the deltas.
- **New public API:**
  - `analyzeConcurrently(...)` and `analysisEvents(for:)`;
  - `FlowDeltaAnalysisEvent`;
  - `FunctionDeltaLookup`, which replaces deep-equality scans in triage and grouping;
  - `SyntaxDigestIndex`, which digests a tree in one pass.
- **Review fixes.** Flow errors are diagnosed per change. Cancellation is prompt. Limits are checked in order. A comparison that repeats a file is analyzed once, with an `unsupportedConstruct` warning.

### B5: CLI scaffold (`dd4957b`; review `42b45e7`)

- **Commands.** `flowdelta` is a root command whose default subcommand is `analyze`. Options come in groups: repository, revisions, output and features.
- **Revisions.** `--staged`, `--unstaged` and `--worktree` select the index or working tree. `A..B` and `A...B` give ranges.
- **Outputs.** `--emit FORMAT=PATH` writes another format. `--report` reads saved JSON in either shape. Writing standard output survives SIGPIPE.
- **Version.** `FlowDeltaVersion.current` names the version in one place.
- **Review fixes.**
  - New output files are private to their owner, and a replaced regular file keeps its permissions. PR #25 moved this into a small C helper (`FlowDeltaFileAccess`, `d954564`).
  - Two outputs at one path are a usage error, found at run time.
  - Analyze's appendices reach the exporters.

### B6: interop exports (`cf5170b`; review `334dd0b`)

- **SARIF 2.1.0.**
  - One note per changed function after noise filtering. The rules are `FD1001` (changed nodes), `FD1002` (only affected nodes) and `FD1003` (a tangled revision).
  - `columnKind` is `utf16CodeUnits`. Each causality trigger gets a code flow.
  - `partialFingerprints["flowDelta/v1"]` is an FNV hash.
- **Affected ranges.** A JSON file lists the lines of each changed file, with the scopes `changed`, `impact` and `functions`. A CodeQL `restrictAlertsTo` data extension lists the same ranges.
- **Diagrams.** Scoped Mermaid draws only what changed. The pull request comment carries a sticky marker and stays within 60,000 characters.
- **Appendices.** `FlowDeltaExportAppendix` adds the JSON `appendices` key and appendix sections to the table and Markdown.
- **Review fixes:**
  - SARIF locations are in the target only; base locations move to the `baseLocations` and `baseDeclaration` properties. Same-named functions are told apart.
  - The CodeQL source root must be absolute (`CodeQLExtensionError.sourceRootNotAbsolute`).
  - Every changed path is listed, whole (`[0, 0]`) when no line is known.
  - Mermaid entity codes, Markdown strings and every line break are escaped in scoped labels.
  - Appendix text splits on CRLF too.
  - `FlowDeltaJSONValue` decodes a whole-number float such as `1.0` as an integer.

### B7: CLI wiring (`2814991`; review `180ff1c`)

- **Analysis.** `analyze` runs concurrently. `--jobs` caps how many files or functions run at once, and progress shows on a terminal.
- **Gate.** `--fail-on` is evaluated after every output is written. It names the tripped conditions on standard error and exits 2.
- **Terminal output.** `--color auto|always|never` respects `NO_COLOR` and `TERM=dumb`. `--width` reads the terminal (TIOCGWINSZ), then `COLUMNS`. `--show-unchanged` brings back UNCHANGED rows.
- **Timings.** `--timings` writes stage times as JSON on standard error.
- **New formats and options.**
  - The formats `sarif`, `ranges`, `codeql-ranges` and `pr-comment`;
  - `--range-scope` and `--ranges-root`;
  - the Mermaid scope, context and label-limit options.

  These formats live in the CLI's own `CLIExportFormat`. The public `FlowDeltaExportFormat` gains no cases.
- **Review fixes:**
  - ranges from a saved report list its changed paths;
  - automatic width applies only on a terminal;
  - colour applies only to the primary output, and `--emit` files are plain and whole;
  - FIFO errors are reported.

### B8: distribution and gates (`d228a6d`; review `219a662`)

- **Summary JSON.** `--json-detail summary` writes a smaller report, decoded as `FlowDeltaJSONSummary` and written with `FlowDeltaReportExporter.jsonSummary`. `analyze --report` reads a summary back where it can. Decoding a summary as a full document throws `FlowDeltaJSONDetailError.summary`.
- **Action.** A composite `action.yml` with scripts in `action/`. It installs the release binary, checked against `SHA256SUMS`, or builds the CLI from source. It makes one `--emit` run, writes the step summary, posts a sticky pull request comment, uploads SARIF, and exits with flowdelta's status last.
- **Release.** `release.yml` builds static musl Linux binaries (x86_64 and arm64, with the Static Linux SDK) and a macOS arm64 binary. It smoke-tests them, the Linux ones in Alpine too, attests build provenance and publishes `SHA256SUMS`. Running it by hand is a dry run.
- **Gates.** `action-test.yml` runs the Action on pull requests. `scripts/perf_gate.py` checks `scripts/perf-budget.json`. A determinism job compares digests from macOS and Linux.
- **Version.** The version is `0.4.0`, and the README covers installation, the Action and the CLI.
- **Review fixes:**
  - the Action updates only its own sticky comment (`comment-author`), and `comment-key` keeps separate comments apart;
  - performance budgets belong to the machine `macos-15`. The pull request job only reports and `release.yml` enforces them. The ratchet accepts only medians from that machine;
  - the Action installs its own version, not `latest`, and can verify attestations;
  - each use writes to its own output directory, sets `exit-code` even on failure, and hints at shallow clones;
  - `pull_request_target` is refused;
  - every summary edge that is kept has both of its ends, as stubs under `endpoints`.

## Lenses and UI (M1–M14)

### M1: coverage core (`206a022`; review `e199917`)

- **Inputs.** `CoverageProviding` mirrors `CallGraphEnriching`. Parsers read lcov (`SF`, `DA`, `BRDA`) and Go coverprofiles.
- **Paths.** A path resolver tries an exact path, then `--coverage-root`, then a unique suffix, and reports ambiguity as a diagnostic.
- **Results.** Each changed node gets a coverage status. The report lists untested changes, and `CoverageGapRenderer` renders them. A node's own lines exclude nested statements.
- **Review fixes:**
  - spellings of one coverage file merge;
  - a file name alone never matches;
  - Go blocks are bounded;
  - empty, BOM-prefixed and padded files parse;
  - Markdown warnings are escaped.

### M2: stack plan (`4f4076f`; review `f3816ae`)

- **Editing.** `FlowConcernEditing` merges concerns and moves members, with deterministic IDs.
- **Planning.** `FlowStackPlanner` takes required edges from the call graph and preferred edges from name references. Until G2, every call that the target kept or added was a required edge. Since G2, a call is required only when the caller needs the callee's change (see G2's planner strength rule). It orders slices with Kahn's algorithm, by priority: cosmetic, then refactoring, then behavioral. A required cycle collapses into one slice.
- **Alignment.** Hunks align as `files`, `hunks` or `mixed`.
- **Scripts.** A POSIX `sh` script, `git` or `graphite` flavour, is written only for a file-aligned plan. It refuses a dirty tree and never pushes.
- **Review fixes.** Literal pathspecs, a guard against untracked files in the way, resolved revisions, and safe reruns. PR #25 protects the checkout (`--no-overwrite-ignore`).

### M3: interdiff (`ff6e133`; reviews `f971f30`, `96d84f2`)

- **Rows.** `FlowInterdiffAnalyzer` compares two iterations of a branch, function by function, with range-diff markers `=`, `!`, `<` and `>`.
- **Inputs.** It accepts saved reports, and falls back to a function-level comparison when limits are hit.
- **Review fixes.** Functions pair by identity, across signature changes and upstream renames. Rewrites count as differences, and a moved file names its old path (`FlowInterdiffReason.location`). Pairs are compared concurrently.
- **Known limits.** A change that moved upstream shows as `<`. A difference only in control flow is never attributed to a base move.

### M4: layout v2 (`50b4449`; `3c502d1`)

- **Rows and sizes.** Ranks stack cumulatively, which fixes overlapping rows. Measured node sizes are honored.
- **Edges.** Long edges get dummy waypoints. Back-edge lanes nest by span, and routing is orthogonal. Long edges stay straight beside an `else if` chain.
- **Ordering and placement.** A median sweep, seeded by anchors and source order, reduces crossings. X placement takes two passes, normalized to the inset.
- **Analysis and tests.** Layout uses A1's dominator tree and loop forest. The 0.3 layout is kept as a test reference.
- **Follow-ups.** `3c502d1` opens each function's delta on its entry node. PR #25 fits large review graphs (`308d821`).

### M5: path delta (`49fd4a0`; review `8615ee8`)

- **Method.** Loops are cut Ball–Larus style, path counts come from saturating dynamic programming, and a depth-first search enumerates only paths that touch a change.
- **Kinds.** Path changes are `added`, `removed`, `retargeted` or `modified`, computed after the noise filter.
- **Limits.** At most 64 path changes and 20,000 search steps per function, with deterministic truncation and a `resourceLimit` diagnostic.
- **Review fixes.** Decisions are consistent, retargeting is judged by terminal, the step budget is fair, and identifiers are shown whole.

### M6: conflict preview (`0e0bb0c`, `574578e`; reviews `cf7b33c`, `681c48e`, `a125e1e`)

- **Findings.** Both branches are analyzed against a shared merge base, concurrently. The findings are:
  - the same statement changed on both sides;
  - data confluence;
  - control confluence;
  - call interference;
  - both sides adding a declaration;
  - overlapping textual hunks.

  They are ranked, capped, and phrased as review prompts, not verdicts.
- **Review fixes:**
  - escaped Markdown;
  - added code placed by text order;
  - declaration edits;
  - call interference through an index;
  - header lines, clamped insertions and language-aware initializers;
  - a block clamp by region, and header ends read from the base text.
- **Known limits.**
  - Calls are matched by a `name(` label, which misses trailing closures and operators.
  - Modified types are not checked for textual overlap.
  - Definitions a branch adds are not traced.

### S0: UI scaffold (`7be1af7`)

- `FlowNodeDecoration` carries a node's state, confidence, coverage and summary count. `ReviewOverlayState` and empty hooks let the overlays extend one decoration pipeline.
- `FlowReviewState` gains optional `collapsesUnchanged`, `showsCoverage` and `highlightedPathID`, nil while off, so state saved by 0.3 hosts still decodes.
- `FlowReviewPreferenceChange` gains `collapseUnchanged(Bool)` and `showCoverage(Bool)` at its end.

### M7: rendering and palette (`3d4a0f7`; review `f7ab47f`)

- **Palette.** One Okabe–Ito `FlowPalette`, light and dark, replaces three palettes.
- **State cues.** Every state has a cue besides colour:
  - added: a "+" badge;
  - removed: a dashed outline and "−";
  - modified: a half fill;
  - affected: a ring;
  - low confidence: a dotted outline.

  Selection merges with these cues instead of overwriting them.
- **Labels.** Labels are vertically centred in measured node sizes (`FlowNodeMetrics`), and accessibility labels lead with the state.
- **Dark Aqua.** The review stays legible in Dark Aqua when the host allows it.
- **Review fixes:**
  - the low-confidence outline draws real dots;
  - each label is typeset once;
  - one focus ring follows the node's shape;
  - legend and triage text meet AA contrast;
  - each state has one spoken name.

### M8: review chrome (`4ddfdcc`; `ef06d53`)

- **Panes.** The graph pane starts at 62% of the width it shares with the source pane, and takes the width a growing window adds. Before / After fits both graphs.
- **Zoom.** Scrollers stay visible, and magnification runs from 0.25 to 2. Fit, and ⌘+, ⌘− and ⌘0 (through `performKeyEquivalent`), control it.
- **Graph bar.** It holds Collapse Unchanged, Paths and Coverage.
- **Segments.** Presentation and slice segments map through `segmentIndex`. `ef06d53` selects the Delta segment through that mapping.

### M9: region collapse (`8d56202`; review `8bf7d17`)

- **What folds.** `FlowGraphCollapse` folds each maximal, fully retained region of at least three nodes into a summary node. Its stable ID derives from the region ID. The entry, the exits and the selection never fold.
- **How it reads.** The label names the construct ("for …"). The node draws its count as a caption, and its accessibility label reads, for example, "Collapsed: for loop, 7 unchanged nodes".
- **Expanding.** Return, a double-click, Expand Region or the accessibility action expands a summary. Expanding animates from the summary's frame, except under Reduce Motion.
- **Review fixes:**
  - Reduce Motion applies view-wide;
  - expanding a nested region keeps the regions around it open;
  - the selection survives collapse;
  - `repeat` loops are named;
  - edges no longer blink on expand.

### M10: explain core (`d0768d3`; review `89bf1c0`)

- **Queries.** `FlowExplainQuery` names a node, a function, or `path:line` with an optional `FlowExplainSide`.
- **Explanations.** `FlowExplainer` and `FlowExplainOptions` build a `FlowExplanation` (`schemaVersion` 1). It gives:
  - the node's state and tier, and its noise;
  - causality chains back to the triggers (depth 8, at most 5 triggers);
  - slice and path membership;
  - coverage;
  - the node's concern and walkthrough step.

  `ExplanationRenderer` writes a text tree, Markdown or JSON.
- **Review fixes.**
  - A location query reads the side asked for, and says which side its line came from.
  - A line resolves to the innermost function.
  - Bidirectional formatting controls are escaped.

### M11: overlays and gutter (`cee358e`; review `faf6e9e`)

- **Paths.** The Paths pop-up highlights one path's nodes and edges, and clears any slice.
- **Coverage.** `setCoverage(_:)` adds "untested" badges and a count to the Coverage toggle.
- **Gutter.** The source pane gains a change gutter. Its marks come from `-U0` hunks, node states and coverage, through `FlowSourceMarks` in Core.
- **Review fixes:**
  - the collapsed Delta stays folded around the highlighted path after a walkthrough;
  - paths and coverage are safe for overloads;
  - the gutter's accessibility stays live, and its marks are cached;
  - untested changes are counted as the noise policy shows them;
  - a final newline ends the last line instead of starting an empty one (`FlowSourceMarks.lineCount`).

### M13: feature CLI (`bbbb867`; reviews `fc6eec1`, `441c8a5`)

- **Commands.** `paths`, `explain`, `interdiff`, `stack` and `conflicts`. `analyze` gains `--paths`, `--coverage`, `--coverage-format` and `--coverage-root`, which add JSON appendices and table and Markdown sections.
- **Review fixes:**
  - `conflicts` and `interdiff` exit 1 when an analysis behind them failed, after writing their output;
  - `--move` accepts a concern ID;
  - `--branch-prefix` is checked up front;
  - a column in `explain --at` is a usage error;
  - a failed analysis is reported before a lookup that misses;
  - the unavailable-subcommand placeholder is gone;
  - conflict previews list their diagnostics.

### M14: graph accessibility and Explain (`e7642cb`–`b564ad9`; merged `5c8c708`; review `063ff37`)

M14 ran in wave 6 alongside this record. It merged into `claude/m4-next` at `5c8c708`, just before this record's first version did (`38d8199`).

- **Explanation text in Core (`e7642cb`).**
  - `ExplanationRenderer`'s tree of branches and its plain-text drawing moved to `FlowDeltaCore` as the package-level `FlowExplanationOutline`.
  - The terminal measuring and control-character escaping it needs moved with it, as `TerminalText`.
  - `ExplanationRenderer`, `DisplayWidth` and `TextTable` now call into Core. Text, Markdown and table output stay byte-identical.
  - A line that names a node of the function records that node's delta ID, so the review can link it.
- **One path route text (`122409e`).** `PathDeltaRenderer` and the review's `ReviewPathText` each built a path change's route. `FlowPathRouteText` in Core now builds it once. The renderer's output is unchanged, and the Paths pop-up now cuts labels by display width, as the CLI does.
- **Explain command (`9899a87`).**
  - `FlowNodeCommand` gains `.explain`, appended last.
  - The menu offers it after Show Source when `FlowNodeMenuContext.canExplain` (default `false`) says the review can explain the node.
  - `FlowExplainer.explain(node:in:of:)` explains a node of a function delta the caller already holds. A node ID that another function delta shares is therefore not ambiguous, as it would be for a `.node(id:)` query.
- **Reading order, region groups and rotors (`99b2584`).**
  - The graph is an accessibility group, "Flow graph", whose children read top to bottom by layout rank, then left to right, then in source order.
  - Each maximal region that is drawn and not collapsed is a group element, `FlowDelta.Review.GraphRegion.<regionID>`. It is named by its construct, size and changes, such as "for loop, 6 nodes, 2 changed". A collapsed summary is a leaf inside the region that holds it.
  - Group elements keep their identity across renders and compute their frames live, so they follow scrolling and zooming. Before/After groups each side by its own regions.
  - Custom rotors Added, Removed, Modified and Affected walk the nodes in reading order. Untested (untested or partly tested) appears while Coverage badges some node.
  - After the review fixes (`d545f84`), rotors move in reading order in both directions and stop at the first and last result. Moving to a result changes nothing until VoiceOver focuses it, which selects it as a click would. A search from a region group starts at the group. As first merged, rotors wrapped around and selected each result they moved to.
  - Hidden noise is drawn unchanged, so it is never Modified.
- **Explain popover (`a09d8f1`).** Explain Change… opens a popover beside a node. It comes from the node menu (control-flow nodes of the function, in Delta and Before/After), from ⌘I on the focused graph's selection, or from each such node's Explain accessibility action. Summaries keep only their Expand action.
  - It shows `FlowExplainer`'s explanation under the review's noise policy, with the coverage and paths the host supplied, laid out as the Core outline the CLI prints.
  - Each line naming a node is a button (`FlowDelta.Review.Explanation.Node.<deltaID>`) that selects it as a click would, expanding a region that hides it. Other lines are selectable text.
  - Copy (`FlowDelta.Review.Explanation.Copy`) copies the explanation as text. Escape closes it and returns focus to the graph.
- **Full Tab loop and zoom buttons (`d40fac0`).**
  - The key view loop runs, in visual order, through:
    - the header controls;
    - the tangled and walkthrough bars;
    - the triage list;
    - the detail header (Presentation, Slice, Slice Direction);
    - the graph bar (Collapse Unchanged, Paths, Coverage, Zoom Out, Zoom In, Fit);
    - the graphs on screen;
    - the source.
  - Every control stays in the loop, and AppKit skips hidden and disabled ones. This closes the follow-up that the graph bar, presentation and slice controls were missing from the Tab loop.
  - New Zoom Out and Zoom In buttons before Fit step the zoom as ⌘− and ⌘+ do. The reference snapshot was re-recorded; the only change is the two zoom buttons.
- **Popover help and Swift 6.2 (`b564ad9`).** The Explain popover gains accessibility help. Locals that shadowed a member their initializer uses were renamed, because Swift 6.2 rejects them; this is the same toolchain gap as `d4a4db7`.
- **Review fixes (`063ff37`).**
  - **Explain (`803099a`).**
    - Explain uses only the coverage and paths of the shown revisions (`displayedCoverage` and the new `displayedPathReport`, the guards the overlays already use). Before, it took the host's coverage and paths even when they covered another revision range.
    - In Before/After, each graph matches the IDs it draws: base IDs in the base graph, target IDs in the target graph. The delta ID goes to the explainer, so it explains the node on the side that was asked. A removed node and an added node that share a graph ID are no longer confused.
  - **Rotors and region groups (`d545f84`).**
    - Rotor searches have no side effects. VoiceOver runs searches repeatedly, for VO-U and type-ahead, and each selection used to update the source and report state to the host.
    - AppKit cannot tell listing from moving, so searches return nil at the ends instead of wrapping.
    - A group asked directly first refreshes through the graph, so it never lists nodes from before a redraw. A group the graph no longer reads lists none.
    - Region groups now conform to `NSAccessibilityElementProtocol`. Before, the graph's navigation order silently dropped them.
  - **Tab loop (`0ef308e`).**
    - The source view leads back to the first header control, so the loop closes.
    - A window first shown without an initial first responder rebuilt the key view loop over the review's own. The review now names the triage list as the window's `initialFirstResponder` when the host has not named one. The loop tests order the window front and check the loop AppKit keeps.
  - **Tests.** The fixes add 8 test methods and replace 2, a net 6, all in the UI bundle. The two replaced rotor tests are changed assertions: rotors now stop at the ends rather than wrapping, and focusing a result selects it rather than moving to it.
- **Tests.** M14 adds 34 test methods:
  - UI 25: `GraphAccessibilityTests`, `GraphRotorTests`, `ReviewExplainTests` and `ReviewTabLoopTests`;
  - Core 6: `ExplainFunctionNodeTests` and `FlowNodeMenuTests`;
  - Export 3: renderer output stays byte-identical.
- **Changed assertions:**
  - `FlowGraphCollapseTests` finds `expandRegion` and `collapseRegion` after the first seven commands, rather than as the last two, because `.explain` now follows them.
  - `FlowDeltaReviewViewTests` expects Explain Change… after Show Source in the node menu, and walks the graph bar's full Tab order to the graph.
  - `FlowDeltaReviewM3Tests` now reaches the tangled banner's Group button, rather than the triage list, three Tab stops after the noise pop-up.

## Validation fixes

Validation added three units to the thirty in `notes/017`:
- G1, for the defects that `notes/019` found;
- L2, for the routing that the diagnostic stills showed;
- G2, for the call-graph defect behind G1's known gap. Wave 7 built it as three units, WU-1 to WU-3.

M14 fixed what the stills showed in the review UI.

### G1: member references (`7675a81`, `a7bbee8`; precision rounds `6e1aa6f`, `fca3900`, `ef3f4e0`; merged `67ac828`, `903adb6`, `5b1cb92`)

G1 fixes the two defects that validation found in `c7a44c1` (`notes/019`). `lowerSwitch` started using `branch.flowCaseSourceHeader`, a computed property that the `SyntaxNode` extension adds. A member access is neither a call nor a bare name reference, so neither the concern grouper nor the stack planner linked the two changes.

- **`MemberReferences` (Core).** It links a change that starts or stops using a member to the change that adds, changes or removes it.
  - **Members.** A method entity, or a declaration in a type's own body that is not an entity of its own:
    - a Swift stored or computed property, protocol property or enum case;
    - a TypeScript or JavaScript field;
    - a Python class attribute;
    - a Go struct field or interface method.

    A Python `self.name = …` or script `this.name = …` assignment in a method also declares one. Local functions are not members.
  - **The precision rules, as merged at `5b1cb92`:**
    1. A change links to another when its body starts or stops reading `.name`, and the other adds, changes or removes that member.
       - "Changes" means its signature or type changed. A change to the body or value alone is body-only.
       - In Python, TypeScript and JavaScript, plain assignments are writes. In Swift and Go they count as reads, because the member must be declared.
    2. A typed receiver links only to its own type, body-only changes included. These are typed receivers:
       - `self`, `this`, `Self` and `cls`, and a Go receiver;
       - a type name or a Swift typealias;
       - a constructor call;
       - a call declared to return the type;
       - a variable named after the type (`cart` for `Cart`).
    3. Any other variable links only when the member is new, or gone, by name everywhere in the analyzed files. That means one declaring type, on both sides, counting unchanged entities, and a name that is not on the case-insensitive list of common names. So this rule never links a body-only change.
       - A Swift implicit member links to the reader's own type or the type it names. Otherwise it uses this rule, and only for a type both sides declare.
    4. These receivers name no type: subscript and other call results, imports, `super`, keywords, and well-known globals (`console`, `Math`, `os`, `fmt`…). Links stay within one language; TypeScript and JavaScript count as one.
    5. In stack plans, every link except a body-only one is a required `member` edge.
       - The definer lands first, or the reader first when the member is removed.
       - Body-only links group but order nothing (`MemberReference.isBodyOnly`).
       - Cycles collapse into one slice, as for calls.
- **Stack planner.** `FlowStackDependencyReason.member` is a new, required reason. The text plan words it "<dependent> and <prerequisite> share a member that one adds, changes or removes and the other uses" (`fca3900`). The first round's wording, "<user> uses a member that <definer> adds or changes", covered only one direction.
- **Concern grouping (`a7bbee8`).** A new step 3 joins two behavioral changes that `MemberReferences` links, with a `reference` link from the user to the definer. Leftover singletons are now step 4.
- **Review history.**
  - **First round** (`7675a81`, `a7bbee8`, merged `67ac828`). It fixed `c7a44c1` but over-linked:
    - its fallback linked any receiver to the only changed definer of a name;
    - it counted writes as uses;
    - its list of common names was small and case-sensitive;
    - a body-only change got a required edge;
    - a removed member got no edge.
  - **Independent review** (`ae3f76a`). It found the over-linking on this repository's history.
  - **Second round** (`6e1aa6f`, `fca3900`, merged `903adb6`). It brought in:
    - typed receivers;
    - names that must be new everywhere;
    - writes, the larger case-insensitive list and the receivers that name no type;
    - signature-only definers;
    - the reader-first edge for removed members;
    - both directions in the plan's wording.
  - **Third round** (`ef3f4e0`, merged `5b1cb92`).
    - Body-only changes group through typed receivers, including constructor calls and calls declared to return the type, but order nothing.
    - Swift and Go assignments count as reads again.
- **Results**, from G1's final re-verify:

  | Check | Before G1 | After |
  |---|---|---|
  | `c7a44c1` `--fail-on tangled` | exits 2 | exits 0 |
  | `c7a44c1` SARIF | `FD1001`, `FD1003` | `FD1001` only |
  | `c7a44c1` stack plan | use landed before its definition | one slice; every branch passes `swift build` in a clone |
  | `flowdelta-tangles` (A9) `concerns.meanARI` | 0.4377 | 0.5219 |
  | `flowdelta-tangles` (A9) `concerns.tangledShare` | 0.9167 | 0.9167 |

  The first round's tangledShare of 0.8333 came from its false links.

  | Commit | Concerns after G1 |
  |---|---|
  | `c7a44c1` | 1 (was 2, tangled) |
  | `d545f84` | 1 |
  | `30d3132` | 1 |
  | `8f81427` | 1 |
  | `148986d` | 3 |
  | `c01fd26` | 3 (2 behavioral) |
  | `7675a81` | 4 |
  | `99b2584` | 3 |
  | `3af3d1d` | 9 (was 11) |

  The UI fixture still groups as 4 concerns, which is correct.
- **Known gap, resolved by G2.** `99b2584`'s stack plan, with its non-source files stripped, still had a `.call` name collision after G1. It came from the call graph, not from member links: a local dictionary subscript, `groups[key]`, resolved to the new test helper `groups(of:)`. G2 removes it twice over: a subscript is not a call, and production code never resolves to a callee in a test path.
- **Tests.** G1 adds 21 test methods and replaces one, a net 20:
  - **Analysis:** 19 added and 1 replaced (net 18), in `MemberReferenceTests`:
    - 7 from the first round;
    - 10 from the second: receivers, writes, common names, receivers that name no type, signature-only definers and the removed-member edge;
    - 2 from the third, replacing 1: body-only groups and typed call results.
  - **Core 1:** the `member` reason is required and round-trips as JSON.
  - **Export 1:** the text plan's member line.

### M14: still fixes (`b49ee20`, `ea7a98b`–`f43453a`; merged `d675b08`, `b9cb3bb`)

Diagnostic stills of the review found these, and M14 fixed them:
- **Dimming.** Dimmed nodes are opaque and blended toward the canvas. Before, they were 0.2 opacity, so edges showed through their labels. Labels and badge text keep 3:1 contrast or better (`ea7a98b`).
- **Paths pop-up.**
  - It keeps a fixed 160 pt width and middle-truncates, with the whole route in its tooltip and accessibility value. AppKit tail-cuts a pop-up's title, so its cell draws the title itself (`cb744c7`).
  - The panes no longer shift when Coverage or Paths change their titles (`acc88d2`, `2b94ad3`).
  - Path titles are plain text in the UI; the CLI and reports keep code spans.
- **Removed functions.** A removed function opens in the base source, titled "Base source", in Delta and Before/After (`3e481f2`).
- **Error Exit.** An Error Exit that no edge reaches is hidden. Delta, the base graph and the target graph now share this one rule (`3e481f2`).
- **Header.** The function title truncates, with its whole text in its tooltip, before the legend drops its words (`e3a2d21`).
- **Collapsed summary.** It shows its node count inside the card, under its label, rather than on its bottom border (`fa6ce5c`).
- **Opening position.** The graph opens on its leading edge when the entry and first change, or the selection, fit there. It decides at the pane's settled size; otherwise it centers the entry (`b49ee20`).
- **Triage selection.** A test now pins that the first display selects the shown function's triage row. That row was already selected on screen (`f4252ed`).

The reference snapshot was re-recorded for these deliberately (`f43453a`). M14's still fixes add 19 UI test methods and replace one, a net 18.

### L2: route tracks (`1f7c619`, `f7483af`; merged `d88757d`)

The stills showed that in `shippingTotal`'s target graph, `return 0 -> Exit` read as flowing into `if priority`, and that the nested back-edge lanes were inverted.
- **Long edges.** They are straightened into as few columns as their layers allow.
- **Tracks.** Each gap's horizontal runs get their own tracks, at least 8 pt apart.
  - Edges leaving one node share a run, as do edges entering one node or one corridor.
  - Where contacts form a cycle, a dogleg splits a run.
- **Lane ties.** Nested lanes that span as many ranks are ordered by source x, then target x, so they do not cross.
- **Invariants.** Every layout fixture checks these, and so do 60 random layouts. The random rounds of the geometry, cycle and determinism tests check them too:
  - no segment passes through a node that is not its endpoint;
  - unrelated edges never overlap collinearly;
  - no bend sits on an unrelated route;
  - no coordinate is negative.
- **Performance.** The p95 layout time for random 30-node graphs is about 7 ms, against a 16.67 ms budget.
- **Tests.** L2 adds 4 layout test methods.

### G2: call resolution and implicit member reads (WU-1 `4507245`–`7cf49b4`, WU-2 `21fecb4`–`cf79fc7`, WU-3 `88a7150`–`18fe46a`; merged `2ffe5e8`, `2ed530d`, `95bbf92`, `b4c2317`, `23a1345`, `a16ac5e`, `40994d2`)

G2 fixes the call-graph defect behind G1's known gap. In `99b2584`, `FlowGraphView+Accessibility.swift` reads a local dictionary as `groups[key]`.
- tree-sitter-swift parses a subscript as a `call_expression` whose `value_arguments` start with `[`, so the call graph saw a call named `groups`.
- `CallGraphBuilder` resolved a call to the only analyzed callable with that bare name, whatever its receiver, type, path or language. That was the new test helper `GraphAccessibilityReview.groups(of:)`.
- The stack planner made every call that the target kept or added a required edge. So production code had to land after a test-support change.

The same guesswork had other effects:
- When a call had no `function` or `callee` field, the callee was the last identifier of its first identifier-like child. So `handlers[k]()`, `f(x)(y)` and `a.b(c)(d)` made calls named `k`, `x` and `c`.
- A Swift member call `x.foo()` has a `navigation_expression` callee, so no Swift member call was extracted at all.
- TypeScript, JavaScript, Python and Go member calls were extracted by name only, so they resolved to any changed `foo`.

G2 also adds the two member reads that G1 missed: JavaScript and TypeScript destructuring, and Swift's implicit `self`.

- **Interface (WU-1, Core).** These are additive, and every new model field is optional.
  - `CallResolution` says how an edge found its callee: `direct`, `receiver`, `name` or `index`. `CallGraphEdge.resolution` holds it. The edge ID ignores it, and nil, as in reports made before G2, is not encoded.
  - `SourcePathRole.isTest(_:)` says whether a path holds tests:
    - a directory on it is `Tests`, `tests`, `test`, `__tests__`, `__mocks__`, `testdata`, `spec` or `specs`, or ends in `Tests`;
    - or the file name matches `*_test.go`, `test_*.py`, `*_test.py`, `conftest.py`, `*.test.<ext>`, `*.spec.<ext>` or `*Tests.swift`.
  - `MemberIndex` holds what G1's member links and the call graph share:
    - each type's full path (`Outer.State` is not `Other.State`), and each member's declaring types on each side, unchanged entities included;
    - each file side's receivers by token offset, read with that path's own snapshot. An entity moved into an added file does not take over its old file's reader (`7cf49b4`);
    - each file's imports, per imported name;
    - a type's resolution from a reader's scope (`resolve(type:in:)`: innermost first, then top level, a unique suffix, an imported alias) and its visibility from the reader (`canSee`).
- **Visibility.** A reader or caller sees another file's type only when it could name it there:
  - **TypeScript and JavaScript:** through an import that names it, or a namespace import with an `X.T` reference. A default import named exactly like the type also counts.
  - **Python:** through `from m import T`, `from m import *`, or `import m` with an `m.T` reference.
  - **Go:** only within the same package directory.
  - **Swift:** a reader in another SwiftPM module (the directory after `Sources/` or `Tests/`) must import the definer's module. When several modules declare the type, the reader's own module wins, then the one module it imports; otherwise nothing links.
  - A type in the reader's own file is always visible.

  Duck-typed Python and `any`-typed TypeScript lose links they had in G1. Precision came first; `testADuckTypedPythonReaderLinksOnlyThroughAnImport` pins the tradeoff.
- **Call sites (A1).**
  - A subscript is never a call. In Swift that is a `call_expression` whose `value_arguments` start with `[`; elsewhere, a subscript or index expression.
  - A callee that is a call result, a parenthesized expression, a closure, `super` or anything unrecognised gives no call.
  - A bare call is a Swift `simple_identifier` or another language's `identifier`.
  - A member call is named by Swift's `navigation_suffix`, TypeScript's and JavaScript's `member_expression.property`, Python's `attribute.attribute` or Go's `selector_expression.field`.
  - A Swift implicit member call, `.foo()`, goes to the external node.
- **Resolution (A2).** Candidates are on the caller's side (the base for a removed call, the target otherwise) and in its language family, where TypeScript and JavaScript are one.
  - **Member call `x.N()`.**
    - A typed receiver (G1's rule 2) resolves to its type's `N`, compared by full type path, when the caller can see that type: `receiver`.
    - Any other variable resolves only when `N` has exactly one declaring type path on both sides, unchanged entities included, that the caller can see, and `N` is not on the call stoplist (`append`, `insert`, `map` and other library names): `name`. A stoplisted name still resolves when Swift argument labels pick out one callee (`7771fd3`).
    - A Go package or Python module alias resolves to the free function `N` in that directory or file: `direct`.
    - An implicit or opaque receiver goes to the external node.
  - **Bare call `N()`.**
    - A name that the caller binds goes to the external node: a parameter, a header identifier, or in Swift a local binding.
    - Swift tries the caller's own containers, innermost first (`receiver`), then free functions (`direct`).
    - Python, TypeScript, JavaScript and Go look only at free functions (`direct`). Go needs the same directory; the others need the same file or an imported name, and a Python `from m import f` resolves only in the module `m` names.
    - A Swift free function in another module needs that module's import.
  - **Ties.** Swift breaks a tie by argument labels, matched against each candidate's parameters (defaults and variadics included) in time proportional to parameters × arguments. Go checks arity. A call that is still ambiguous goes to the external node. A pair resolved more than once keeps its strongest resolution.
  - **Walks.** The call-site, binding and concern-token walks use explicit stacks and keep the old preorder, so deep nesting cannot overflow them.
- **Test and production boundary (A3).**
  - A caller or reader outside test paths drops candidates in test paths before any uniqueness check. A test sees every candidate, since tests call production code.
  - The boundary applies to call resolution, to G1's member links (`MemberReferences.definers`) and to the IndexStore enricher's name matches.
  - This alone keeps `99b2584`'s production code away from `groups(of:)`, even if a name were unique.
- **Planner strength (A4).** A call that the target keeps or adds is a required `call` edge only when the caller needs the callee's change.
  - Any call needs a callee that is added or renamed, since the caller calls a name that only the target declares.
  - A `name` call needs nothing else. A match by name alone is too weak to force an order, even for a callee whose signature changed, since the name may belong to another declaration.
  - Any other call, including one without a resolution, also needs a callee that moved or whose interface may have changed:
    - a TypeScript or JavaScript callee always may. Its header misses an inferred result type, and an added `export`, which sits in the enclosing `export_statement` rather than in the declaration;
    - so may a callee without a header on either side, as in reports made before 0.3.2;
    - so may a callee whose header is empty on either side. That is a declaration without a body field, whose whole text is its body: a Swift protocol requirement or subscript, or a TypeScript interface method;
    - any other callee changes its interface when its declaration header or parameter clause changes.
  - Otherwise the call orders nothing. A callee whose body alone changed still groups with its caller, but is not its prerequisite, as G1's rule 5 does for members.
  - A move is required because it changes the import path in Go, Python, TypeScript and JavaScript, and can change the module in Swift.
  - `removedCall` and the dependency reasons are unchanged.
- **Grouping step 1 (A5).** `direct`, `receiver` and `index` edges, and edges without a resolution, join a caller and callee in any state. A `name` edge joins them only when the callee was added or removed.
- **Member reads (A6).**
  - **Destructuring.** In JavaScript and TypeScript, `const {width} = frame` and `({width} = frame)` read `frame.width`, and `const {w: width} = frame` reads `frame.w`. The value is the receiver. Rest patterns, computed keys, nested patterns and destructured parameters read nothing.
  - **Implicit `self`.** In a Swift callable declared in a type, a bare identifier reads the type's member when nothing in the callable binds that name: a parameter, a header identifier, a pattern, a local, a `for` item, a closure parameter, a nested function, `catch`'s `error`, a setter's or observer's named parameter, or `newValue` and `oldValue`. Bindings are collected over the whole body, ignoring scope, which can only miss a link. The read is recorded like `self.x`, so rewriting `self.x` as `x` is neither a start nor a stop.
  - **Implicit members.** A Swift `.x` links only to an enum case or a `static`/`class` member. A key path `\.x` still reads instance members.
  - **Receiver changes.** A read starts or stops when its receiver changes, not only when its count does (`edfea67`), so moving a call to another object is seen.
  - **Speed.** The member index no longer reads every line or method body (3.5× faster), and the call-result scan matches a parenthesis past string interpolations in linear time (a 3,000-line body went from 9.2 s to 0.1 s).
- **IndexStore enricher (A7).**
  - A symbol's definition locates the internal node whose range holds it, columns included on the range's first and last lines. Implicit definitions locate nothing: a struct's synthesized `init()` sits at the type's name, and on a one-line type it would locate the method beside it.
  - A call is `name` when an end matched an internal node only by name. Otherwise it is `index`, whether each end's definition located an internal node or the end is external.
  - An `index` call upgrades the source edge for the same pair to `index`, and keeps its state.
  - Names match only nodes that no definition in the analyzed files located, since a located node is known by its own symbol. A caller outside test paths never matches a node in a test path by name. The caller's path is repository-relative: its node's path, or else its file's path below the checkout, so a checkout inside a `test` directory is still production code.
  - An edge that the target keeps or adds gives way when the index contradicts it:
    - an edge to an external `N`, when the index links the same caller to an internal node named `N`;
    - a `name` edge to a located node, when the index records the same caller calling a different symbol with that node's simple name.

    An external node that this leaves without edges goes too. Removed edges stay, since the index reads only the target.
- **Review rounds.** Each unit had independent read-only reviews until one found nothing, and each defect became a failing test first.
  - **WU-1 (five rounds).**
    - The first version linked a setter's parameter to a same-named property, joined types that only shared a last name, linked TypeScript `Props` across files, and lost a recall case at `MemberRevision:207`.
    - The next review found an implicit `.base` linked to a stored property, imports counted per module rather than per name, a single declarer that skipped the import check, and Swift modules whose same-named types collided.
    - Then quotes inside comments in a TypeScript import list, and a Swift read into a module the file never imports.
    - WU-2's measurements then found the `fileByPath` defect: an entity moved into an added file took over its old file's base reader, which then had no imports.
  - **WU-2 (three rounds).**
    - 19% of its first `name` edges were false (`Set.insert` and other library calls). The stoplist, label matching and module rules fixed that; afterwards WU-2 checked each of the 181 `name` edges on `c5bb248..ba43e54` and found none false.
    - Its first label matcher was exponential in the number of arguments.
    - The last review compared the old recursive token walk with the new one over 580 repository files: identical.
  - **WU-3 (two rounds).** An empty header counted as body-only, so a protocol requirement whose result changed did not order its caller and the `--move` slice failed to type-check (`c23056d`). The enricher's implicit definitions, columns and relative paths were also fixed (`6bed43e`).
- **Results.**

  | Check | Before G2 | After |
  |---|---|---|
  | `99b2584` stack plan | a required `.call` edge from production code to `groups(of:)` | 3 slices, no edges; only the 5 tests call `groups(of:)`, each by `receiver` |
  | `flowdelta-tangles` (A9) `concerns.meanARI` | 0.5219 | 0.5526 |
  | `flowdelta-tangles` (A9) `concerns.tangledShare` | 0.9167 | 0.9167 |
  | `c5bb248..ba43e54` call graph: nodes, edges, external nodes | — | 1,067, 3,718, 436 |
  | `c5bb248..ba43e54` internal edges by resolution | — | 1,019: `receiver` 807, `name` 181, `direct` 31 |
  | `c5bb248..ba43e54` concerns | — | 3; `FlowGraphView.display` joins the main concern through implicit-self reads of `activeNodeIDs` and `pendingRemoval` |

  | Commit | Concerns after G1 | After G2 |
  |---|---|---|
  | `c7a44c1` | 1 | 1 |
  | `d545f84` | 1 | 1 |
  | `30d3132` | 1 | 1 |
  | `8f81427` | 1 | 1 |
  | `148986d` | 3 | 3 |
  | `c01fd26` | 3 | 3 |
  | `7675a81` | 4 | 4 |
  | `99b2584` | 3 | 3 |
  | `3af3d1d` | 9 | 9 |

  Measured on the release build at `f87fd91`.
- **Tests.** G2 adds 122 test methods:
  - **Core 19:** WU-1's resolution, boundary and member-index tests, and WU-3's 9 planner tests:
    - a body-only callee, a changed header, a changed parameter clause, a renamed or moved callee;
    - `name` calls to a new or renamed callee, and to a callee that both sides declare;
    - callees with an empty header, TypeScript and JavaScript callees, and callees without headers.
  - **Analysis 103:** WU-1's member-read and visibility tests (50); WU-2's call-site, resolution and deep-nesting tests in all four languages (51); and WU-3's 2 stack plans: a Swift protocol requirement whose result type changes, and a TypeScript function whose inferred result type changes, each landing before its caller.
  - **IndexStore extension 8:** 6 against a compiled index, and 2 of the merge rules. The 6 cover `index` edges and upgrades, an external name giving way, a `name` edge that a USR contradicts, the boundary (in a checkout inside a `test` directory too), implicit definitions, and two definitions on one line.
  - The CLI cycle fixture (`StackCommandTests`) now also renames `ping`'s parameter. That restores its cycle with the moved `pong` through the planner's conservative rule: ping's header changes and pong moves, though Swift would build either way.

### P1: review UI fixes (`fe71dab`, `f7f0a63`, `16ee2f4`, `98bbc7a`; merged `256dbc0`)

- **Triage table.** Its two columns plus spacing came to 332 pt in a 300 pt pane, so the "…" of a long entity name was drawn outside the clip view. The change column now has a fixed width and the entity column fills the rest (`lastColumnOnlyAutoresizingStyle`). A test hosts the review at 1,000, 1,280 and 1,600 pt and checks that the table and every entity cell fit the clip view.
- **Gutter.**
  - Glyph fonts are cached per point size instead of being created on every draw.
  - Line accessibility elements can be read off the main thread without trapping.
  - Their frames are computed when asked for. The first version laid out the whole file to mark lines, which took a 40,000-line file from 14.7 s to 26.6 s to display. Lazy frames remove that layout.
  - The one-off crash at `FlowSourceGutterView.swift:247` stays unexplained: that font is non-optional and its size is clamped. If it recurs, capture a backtrace.
- **swift-snapshot-testing** is pinned to exactly 1.19.7. Under macOS 27, 1.19.4 threw `-[NSConcreteValue CGRectValue]` on any image mismatch instead of reporting a diff. Only the snapshot library moved in either `Package.resolved`; swift-argument-parser stays at 0.5.0 in the root.

### P2: deeply nested source (`3bc3555`–`eb66ecd`; merged `f87fd91`)

Most passes over a syntax tree recursed once per level. About 2,000 nested calls crashed a release `analyze` with SIGBUS, and about 500 a debug build. 0.3.x crashed the same way.

- **Limit.** A file nested deeper than `AnalysisLimits.maximumSyntaxDepth`, 240 syntax levels, fails with `SourceSyntaxParserError.nestingLimitExceeded(limit: 240)`, reported as a resource-limit error. Other files still analyze, and the run exits 1.
  - Among some 44,000 Swift, Python, Go, TypeScript and JavaScript files, the deepest hand-written one nests 142 levels and the deepest Swift file 57.
  - A full JSON report nests about twice as deep as its deepest syntax tree, and JSON allows 512 levels, so a higher limit would allow reports that cannot be written.
- **Walks.** Syntax conversion, entity extraction, the noise classifier's `collectSyntax`, and WU-2's call-site and token walks use explicit stacks and keep their visiting order. The first version copied every node and allocated an array per level, making parsing 25–30% slower; `9f266b5` walks children in place.
- **Deep stacks.** The passes that still recurse run on threads with 16 MB stacks. At the limit they need at most 4 MB unoptimized and 1 MB optimized.
  - `DeepStackExecutor` is a task executor with one such thread per core, used by the concurrent analysis and interdiff.
  - `DeepStack.run` runs a synchronous API on a fresh deep thread and waits, or inline when already on one: both `FlowDeltaAnalyzer.analyze` overloads, `SourceAnalyzer.analyze`, synchronous `FlowConflictAnalyzer.preview` and `MatchedFlowDeltaBuilder.build`. It rethrows the body's error and passes on cancellation.
  - Every CLI command runs on a deep stack, including exports and JSON encoding and decoding.
  - Threads start through `pthread_create` with a checked result. If one cannot start, `run` works inline and the executor hands jobs to the global concurrent executor, so nothing hangs.
- **A file that fails on either side** is left out of triage, the call graph, member links, concern type scopes and grouping on both sides, and reports only its error. Before, every entity on the side that analyzed showed as added or removed, and so did a file over the node limit in 0.3.
  - `stack` keeps its diff in an "Unanalyzed changes in …" slice, labelled `[unanalyzed]` and marked `isUnanalyzed` in JSON.
  - `interdiff` gives it no rows and warns "Not compared: … could not be analyzed".
  - `conflicts` warns "Unknown overlap in …", and never says a plain "No findings" while a file failed.
  - A file counts as failed when it has an error diagnostic with a path and no range: the whole-file parse failure. Flow-build errors always carry a range.
- **Release smoke test.** `release.yml`'s `linux-smoke` job runs the static binary, on the runner and in Alpine, on a 5,000-deep file and a 230-deep file. It requires exit 1, the nesting error for the first, and an analysis of the second. This checks musl's thread stacks on every release run.
- **Reviews.** The first review found that `interdiff` still crashed within the limit, that the synchronous APIs overflowed a 512 KB thread from depth 197, and the misleading one-sided delta. The second found the three misleading messages above. The third found nothing.

### Release build (`a648eaf`, `0bca9e1`)

The first `release.yml` dry runs failed on the static musl build:
- musl declares no `renameat2` wrapper. `flowdelta_install_new_file` now makes the system call directly, with `RENAME_NOREPLACE` defined when missing.
- swift-argument-parser 0.5.0 imports only Glibc, so it could not compile against musl. Every `release.yml` job now pins 1.8.2 before building, so all three binaries match. The root `Package.resolved` stays at 0.5.0, so CI keeps building the 0.x range that GitX needs. Two help-text tests accept both versions' "default:" wording.

## PR #27 review fixes

The bots that reviewed PR #27 (CodeRabbit and Codex) left 19 comments. The integrator routed each to the unit that owned the code.

- **A7** (`ea392fb`, merged `a3f3bb2`; 3 analysis tests).
  - A Go composite-literal key counts as a read. In a map literal it reads a variable, so `t := x; return map[int]int{t: t}` no longer inlines `t`.
  - A value that reads a name is not moved into a `typeof` operand, where it would hide the read's ReferenceError.
  - A computed property key converts its operand, so it acts in order.
  - Qualified `Swift.assert`, `Swift.precondition` and `XCTest.XCTAssert…` are autoclosure calls, like their bare names.
  - `structuralDigest` and `SyntaxDigestIndex` share one digest formula, `SyntaxNode.combinedDigest(childDigests:)`.
- **M13** (`41bc334`, `be06d3e`, `fe7ab57`, merged `7a8f6e0`; 2 CLI and 2 Core tests).
  - `paths --function` picks the function from the report as analyzed, then applies noise.
  - A repeated `stack --move` into a numbered slice resolves to that slice's first concern that is still live.
  - `FlowConflictPreview` keeps its old public initializer as an overload.
  - Analysis errors are deduplicated by path, range and message, rather than by diagnostic ID.
- **B8** (`10287d7`, `88c1539`, `39ec948`, `9ba06a1`, `96c7268`, merged `0879ae9`).
  - **Summary edges.** A modified summary edge keeps both sides: `oldSource`, `oldTarget` and `oldLabel`, or `oldSymbol`, `oldDefinition` and `oldUse` for data edges, with stubs for the base ends. Read-back pairs the base edge correctly, so `--fail-on behavioral` agrees with the full report.
  - **Noise policy.** A summary records its top-level `noisePolicy`. Read-back refuses one written under a filter, or one that records no policy (`ReportLoaderError.filteredSummary`).
  - All of these fields are optional, so the schema stays at version 1.
  - **Action.** `action/validate.sh` runs first and records `exit-code=64` for an invalid input. The last step always sets `exit-code`:
    - 64 for invalid input;
    - 1 for an install failure;
    - the analyze step's status when that step failed;
    - otherwise flowdelta's status. A 0 becomes 1 when the step summary, comment or SARIF upload fails.

    `action-test.yml` runs invalid inputs end to end.
  - **`perf_gate.py`.**
    - Ratcheted limits stay at 1 ms or more.
    - Medians must name exactly the budget's ranges.
    - `runs` must be at least 1 and `warmup` at least 0, as whole numbers.

    The fixes add 3 Python unit tests.
  - **Tests.** 2 CLI tests and 1 Export test, one of them a real switch whose case edges are modified, read back from a summary.
- **Explain popover.** The bots also flagged it for stale coverage and paths. M14 had already fixed that (`803099a`).

## Integration fixes

- **`1272bda`.** It lowers only `MatchedFlowDeltaBuilder.swift`'s coverage floor, to 97.20%, with the maintainer's approval. A7 and A8 moved covered code out of the file. The three uncovered regions, interpolations in a debug log, now count for more of a smaller file.
- **PR #25 (Codex).** Besides the fixes listed by unit, it reports incomplete analyses and keeps Git and export detail (`f3ad387`), and completes keyboard navigation of the graph bar (`308d821`).
- **`6318736`.** It covers a decoded graph that repeats a node ID.
- **`4029fdd`.** It bounds the 5,000-node path search test at 2 s, so a loaded debug run cannot trip it.
- **`4d5d99e`.** In the smoke run, a branch without the stack property is a non-match: `git grep` exiting 1 no longer aborts the run.

## Compatibility notes for 0.4.0

- **JSON.**
  - Every JSON document declares `schemaVersion: 1` at its top level, beside the report's keys in the bare shape. A plain `RevisionFlowDeltaReport` decoder still reads it.
  - `FlowDeltaJSONDocument` reads 0.3 JSON, which has no version, and rejects a newer version.
  - JSON may carry an `appendices` object.
- **Summary JSON.** `--json-detail summary` writes `"detail": "summary"` beside `schemaVersion`.
  - It keeps, per file, the entity changes.
  - Per changed function, it keeps the counts, classifications and noise level. It also keeps each node that is not retained, with its id, kind, label, state, ranges, noise and causality, and the control and data edges that are not retained. A modified edge also keeps its base side: `oldSource`, `oldTarget` and `oldLabel`, or `oldSymbol`, `oldDefinition` and `oldUse`.
  - Under `endpoints`, a stub of each retained node those edges join.
  - The concerns, diagnostics, walkthrough and appendices, and the top-level `noisePolicy` it was written under.

  The base-side fields and `noisePolicy` are optional, so the schema is still version 1. `analyze --report` reads back only a summary written under `show-all`. Decode it as `FlowDeltaJSONSummary`. Decoding it as `FlowDeltaJSONDocument` throws `FlowDeltaJSONDetailError.summary`.
- **`MatchTier.signature`.** A new case. Exhaustive `switch` statements need it, and a 0.3 binary cannot decode a report that uses it.
- **Call resolution (G2).**
  - `CallGraphEdge.resolution` is a new optional field of the new enum `CallResolution`. It is not encoded when nil, so 0.3 reports decode with nil resolutions, and a 0.3 binary ignores it in a 0.4 report.
  - `SourcePathRole` is new public API in Core.
  - Call graphs differ from 0.3 for the same revisions: subscripts are not calls, member calls resolve through their receivers, and a production caller never resolves to a test path. So stack plans, concerns and conflict confidence can differ too.
  - A stack plan orders a caller after its callee only when the caller needs the callee's change (G2's planner strength rule).
  - The IndexStore extension marks its edges `index` or `name`, and drops the source edges that the index contradicts.
  - Member links and calls to another file's type need the reader to be able to name it: an import that names it in TypeScript, JavaScript and Python, the same package in Go, and the module's import in Swift. Untyped readers that never import the definer lose links they had in earlier 0.4 builds.
- **Nesting limit (P2).**
  - A file nested deeper than 240 syntax levels fails with `SourceSyntaxParserError.nestingLimitExceeded(limit:)`, a new case. Exhaustive `switch` statements need it.
  - A file that fails on either side, for any reason, now contributes no entity changes, deltas, call-graph nodes or concern members on either side. In 0.3 a one-sided failure listed every entity of the other side as added or removed.
  - `FlowStackSlice` gains optional `isUnanalyzed`, absent unless true. An unanalyzed slice keeps `kind: behavioral`, so older decoders still read it.
  - `conflicts` text says "No findings in the analyzed files" and adds an "Unknown overlap" warning when a file failed. `interdiff` adds a "Not compared" warning.
  - Analyses run on FlowDelta's own threads with 16 MB stacks. A synchronous API called from any thread, the main thread included, blocks that thread until the analysis finishes, as before.
- **Release binaries** are built with swift-argument-parser 1.8.2; the package still accepts any version from 0.4.3 below 2.0. Help text shows 1.x's wording, such as "(values: …; default: X)".
- **Review enums.** `FlowReviewPreferenceChange` gains `collapseUnchanged(Bool)` and `showCoverage(Bool)`, and `FlowNodeCommand` gains `expandRegion`, `collapseRegion` and `explain`, at their ends. Hosts that switch over them exhaustively must add the cases. `FlowNodeMenuContext` gains `canExplain`, default `false`.
- **`FlowExplainer.explain(node:in:of:)`** (new in 0.4). Explains one node of a function delta the caller holds; pass the function and file unfiltered.
- **`FlowReviewState`.** It gains optional `collapsesUnchanged`, `showsCoverage` and `highlightedPathID`, nil while off.
- **CLI.**
  - The table hides UNCHANGED rows unless `--show-unchanged` is given, and on a terminal it is coloured and fitted to the width. The library default (`listsUnchangedEntities: true`) is unchanged.
  - `analyze` is a subcommand and the default. A subcommand is recognized only as the first argument.
  - Usage errors exit 64.
- **`FlowSourceMarks.lineCount`** (new in 0.4). A final newline ends the last line rather than starting another: `"a\nb\n"` has two lines. A mark between lines at `lineCount` follows the last line.
- **Moved type.** `UnifiedDiffParser` moved from `FlowDeltaGit` to `FlowDeltaCore`.
- **Go qualified names.** Methods on receivers with two or more type arguments read `*Map[K, V].Get(...)`.
- **Analysis output.**
  - An unchanged callable over the flow limit no longer reports "Skipped flow graph".
  - The single-file `SourceAnalyzer.analyze` enforces `maximumSyntaxNodesPerEntity`.
  - Swift, TypeScript and JavaScript def-use, decision labels and control `affected` all changed meaning, as A5 and A8 describe, so 0.4 reports differ from 0.3 reports of the same revisions.
- **Git.** Git 2.30 or later is required at run time.

## Authored verification

- **Tests.** At `6318736` the package has 1,395 XCTest cases (my count, see `notes/019`):
  - Analysis 453;
  - Core 357;
  - Export 201;
  - UI 171;
  - CLI 136;
  - Git 46;
  - Layout 31.

  After `6318736`, these units added test methods (net counts):
  - M14: 34 (UI 25, Core 6, Export 3), and 6 more in UI from its review fixes;
  - G1: 20 (Analysis 18, Core 1, Export 1);
  - M14's still fixes: 18 in UI;
  - L2: 4 in Layout;
  - the PR #27 review fixes: 10 (Analysis 3, CLI 4, Core 2, Export 1), plus 3 Python tests of `perf_gate.py`.

  So the source has 1,487 at `5b1cb92`: Analysis 474, Core 366, UI 220, Export 206, CLI 140, Git 46 and Layout 35. That is a source count; this record did not run the suite there.

  Wave 7 then added 157: G2 122 (Analysis 103, Core 19), P1 5 (UI) and P2 30 (Analysis 21, CLI 7, Core 2). The IndexStore extension gained 8, which the package count leaves out.

  The final gate at `f87fd91` ran all 1,647: Analysis 598, Core 387, UI 225, Export 206, CLI 147, Git 46 and Layout 38.
- **Unit tests.** Each unit started from failing tests named in its brief.
- **Minimality and determinism.** The minimality suite pins the c7a44c1 and 3af3d1d acceptance cases.
- **Goldens.** The default table, Mermaid and Markdown goldens are unchanged since 0.3. New goldens pin full JSON, summary JSON and SARIF.
- **UI tests.** Native AppKit tests cover every new control. They run with Reduce Motion both on and off, because CI runners have it off.
