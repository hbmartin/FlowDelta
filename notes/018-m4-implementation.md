# M4 implementation record

Date: 2026-12-02, with M14 and G1 added on 2026-12-03

M4 ships as `0.4.0`. It was built against the design in `notes/017-m4-design.md`, on the integration branch `claude/m4` (merged to `main` as PRs #23 and #24) and then on `claude/m4-next`. Milestone validation follows in `notes/019-m4-validation.md`.

## How it was built

- **Units in waves.** Thirty units ran in seven waves (0, 1a, 1b, 2, 3, 4, 5, 6), as `notes/017` lists. Each unit worked in its own Git worktree on a branch `claude/m4-<unit>` and owned a disjoint set of files. It started each behavior from a failing test. The integrator merged each unit with `--no-ff` after a code review, sent review findings back to the unit, merged the fixes as a separate merge, and ran the full gate before starting the next wave.
- **Pull requests.**
  - PR #23 (waves 1a–4) and PR #24 merged `claude/m4` into `main` (`836b0e3`). CI passed there on macOS (Xcode 26.0, Swift 6.2) and on both Linux jobs.
  - PR #25, from a separate Codex session, fixed review findings on PR #23 and merged into `claude/m4` before PR #24.
  - Wave 5 was then merged on `claude/m4-next`, at `6318736`; the size and test counts below are measured there. Wave 6 then merged M14 (`5c8c708`) and this record (`38d8199`).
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
- **Planning.** `FlowStackPlanner` takes cross-slice edges from the call graph and name references, split into required and preferred. It orders slices with Kahn's algorithm, by priority: cosmetic, then refactoring, then behavioral. A required cycle collapses into one slice.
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

### G1: member references (`7675a81`, `a7bbee8`; merged `67ac828`)

G1 fixes the two defects that validation found in `c7a44c1` (`notes/019`). `lowerSwitch` started using `branch.flowCaseSourceHeader`, a computed property that the `SyntaxNode` extension adds. A member access is neither a call nor a bare name reference, so neither the concern grouper nor the stack planner linked the two changes.

- **`MemberReferences` (Core, `7675a81`).** It finds, across a revision's changed entities, a new use of `.name` and the change that adds or changes that member.
  - **Members.** A method entity, or a declaration in a type's own body that is not an entity of its own:
    - a Swift stored or computed property, protocol property or enum case;
    - a TypeScript or JavaScript field;
    - a Python class attribute;
    - a Go struct field or interface method.

    A Python `self.name = …` or script `this.name = …` assignment in a method also declares one. Local functions are not members.
  - **Uses.** A use counts only when it is new: the new body reads `.name` more often than the base body did.
  - **Precision.** A use links to a definer only when one of these holds:
    - the receiver names the definer's type (`self`, `this`, `Self` or `cls` inside it, the type's name, or that name with a lowercase first letter);
    - the definer is the only one for that name, and the name is not one of about 50 common names such as `count`.

    A Swift implicit member such as `.python` links only to a case or property, not to a method.
  - **Language.** Links stay within one language. TypeScript and JavaScript count as one.
- **Stack planner (`7675a81`).** Each link becomes a required dependency with the new reason `FlowStackDependencyReason.member`, so the definition's slice lands first. The text plan says "<user> uses a member that <definer> adds or changes".
- **Concern grouping (`a7bbee8`).** A new step 3 joins two behavioral changes that `MemberReferences` links, with a `reference` link from the user to the definer. Leftover singletons are now step 4.
- **Results:**

  | Check | Before | After |
  |---|---|---|
  | `c7a44c1` concerns | 2 (tangled) | 1 |
  | `c7a44c1` `--fail-on tangled` | exits 2 | exits 0 |
  | `c7a44c1` SARIF | `FD1001`, `FD1003` | `FD1001` only |
  | `c7a44c1` stack plan | use landed before its definition | one slice; G1 checked that every branch passes `swift build` in a clone |
  | `3af3d1d` concerns | 11 | 9 |
  | `flowdelta-tangles` meanARI (A9) | 0.4377 | 0.5239 |

  One tangle's score dropped, because of an earlier link across commits. The UI fixture still groups as 4 concerns, which is correct.
- **Tests.** G1 adds 9 test methods, and changes no existing assertion:
  - Analysis 7, in `MemberReferenceTests`:
    - a member added in one entity and used in another, in Swift, TypeScript, JavaScript, Python (class attribute and `self.` assignment) and Go;
    - unchanged and common names;
    - an ambiguous name that links only through its type;
    - an existing use;
    - Swift implicit members;
    - the stack plan's required edge;
    - determinism.
  - Core 1: the `member` reason is required and round-trips as JSON.
  - Export 1: the text plan's member line.

## Integration fixes

- **`1272bda`.** It lowers only `MatchedFlowDeltaBuilder.swift`'s coverage floor, to 97.20%, with the maintainer's approval. A7 and A8 moved covered code out of the file. The three uncovered regions, interpolations in a debug log, now count for more of a smaller file.
- **PR #25 (Codex).** Besides the fixes listed by unit, it reports incomplete analyses and keeps Git and export detail (`f3ad387`), and completes keyboard navigation of the graph bar (`308d821`).
- **`6318736`.** It covers a decoded graph that repeats a node ID.

## Compatibility notes for 0.4.0

- **JSON.**
  - Every JSON document declares `schemaVersion: 1` at its top level, beside the report's keys in the bare shape. A plain `RevisionFlowDeltaReport` decoder still reads it.
  - `FlowDeltaJSONDocument` reads 0.3 JSON, which has no version, and rejects a newer version.
  - JSON may carry an `appendices` object.
- **Summary JSON.** `--json-detail summary` writes `"detail": "summary"` beside `schemaVersion`.
  - It keeps, per file, the entity changes.
  - Per changed function, it keeps the counts, classifications and noise level. It also keeps each node that is not retained, with its id, kind, label, state, ranges, noise and causality, and the control and data edges that are not retained.
  - Under `endpoints`, a stub of each retained node those edges join.
  - The concerns, diagnostics, walkthrough and appendices.

  Decode it as `FlowDeltaJSONSummary`. Decoding it as `FlowDeltaJSONDocument` throws `FlowDeltaJSONDetailError.summary`.
- **`MatchTier.signature`.** A new case. Exhaustive `switch` statements need it, and a 0.3 binary cannot decode a report that uses it.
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

  M14 adds 34 test methods (UI 25, Core 6, Export 3), its review fixes 6 more in UI, and G1 9 more (Analysis 7, Core 1, Export 1). So the source has 1,444 at `67ac828`: Analysis 460, Core 364, Export 205 and UI 202. That is a source count; this record did not run the suite there.
- **Unit tests.** Each unit started from failing tests named in its brief.
- **Minimality and determinism.** The minimality suite pins the c7a44c1 and 3af3d1d acceptance cases.
- **Goldens.** The default table, Mermaid and Markdown goldens are unchanged since 0.3. New goldens pin full JSON, summary JSON and SARIF.
- **UI tests.** Native AppKit tests cover every new control. They run with Reduce Motion both on and off, because CI runners have it off.
