# FlowDelta

FlowDelta is a deterministic Swift library and CLI for explaining how a Git change alters program control and data flow. It parses Swift, TypeScript/JavaScript, Python, Go, and Rust into normalized syntax trees; matches declarations and syntax across revisions; constructs statement-level control-flow graphs; and renders matched graph deltas with native AppKit.

Every language also includes intraprocedural def-use deltas, explicitly basis-labeled data-context impact, and backward slicing. Swift and TypeScript/JavaScript read definitions and uses from the identifier leaves of each statement's syntax (argument labels, member names and object keys are not uses); Python, Go and Rust read them from syntax-tree binding rules. Source-derived call neighborhoods are always available. They can be enriched for Swift by the separately resolved IndexStoreDB extension, and for Go and Rust by SCIP indexes (`analyze --scip`).

## Install

### Release binaries

Each release has a `flowdelta` binary for Linux x86_64 and arm64 (static musl builds, so they run on any distribution, Alpine included) and for macOS arm64, with a `SHA256SUMS` file and a build provenance attestation:

| Platform | Asset |
|---|---|
| Linux x86_64 | `flowdelta-linux-x86_64.tar.gz` |
| Linux arm64 | `flowdelta-linux-aarch64.tar.gz` |
| macOS arm64 | `flowdelta-macos-arm64.tar.gz` |

```sh
version=0.4.0
asset=flowdelta-linux-x86_64.tar.gz
base=https://github.com/hbmartin/FlowDelta/releases/download/v$version
curl -fsSLO "$base/$asset"
curl -fsSLO "$base/SHA256SUMS"
sha256sum --check --ignore-missing SHA256SUMS   # macOS: shasum -a 256 --check --ignore-missing SHA256SUMS
gh attestation verify "$asset" --repo hbmartin/FlowDelta   # optional: the GitHub workflow that built it
tar -xzf "$asset" flowdelta
./flowdelta --version
```

The macOS binary is not notarized. `curl` leaves no quarantine attribute; for a copy downloaded with a browser, run `xattr -d com.apple.quarantine flowdelta`.

FlowDelta runs `git`, version 2.30 or later (it passes `--end-of-options`). It uses `FLOWDELTA_GIT` when that names an executable, and otherwise the first `git` on `PATH`.

### Build from source

Swift 6.2 or later builds the CLI on macOS 15 and on Linux:

```sh
swift build -c release --product flowdelta
.build/release/flowdelta --version
```

### GitHub Action

The repository is also a composite action, for `pull_request` and `push` workflows. It checks every input, installs the release binary for the runner (checked against `SHA256SUMS`) or builds the CLI from source, runs `flowdelta analyze` once with an `--emit` for every format you ask for, writes the pull request comment as the job's step summary, posts or updates that comment on the pull request, optionally uploads SARIF to code scanning, and then exits with flowdelta's status, so `fail-on` fails the job only once everything else is done.

```yaml
on:
  pull_request:

permissions:
  contents: read
  pull-requests: write # the comment
  security-events: write # only for sarif: true

concurrency:
  group: flowdelta-pr-${{ github.event.pull_request.number }}
  cancel-in-progress: true

jobs:
  flowdelta:
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803 # v6.1.0
        with:
          fetch-depth: 0 # both revisions must be in the clone
          persist-credentials: false
      - uses: hbmartin/FlowDelta@v0.4.0
        with:
          fail-on: behavioral
          sarif: true
```

| Input | Default | Meaning |
|---|---|---|
| `version` | the release of the action's own source | The release to install, such as `0.4.0`, or `latest`. By default the action installs the version its own `FlowDeltaVersion.swift` names, so its scripts and the binary match even when you pin the action to a commit. |
| `verify-attestation` | `false` | Also check the asset's build provenance with `gh attestation verify --repo` the action's repository. |
| `build-from-source` | `false` | Build the action's source with the runner's Swift 6.2 or later instead. On macOS the action picks Xcode 26 when the default Xcode is older. |
| `base`, `head` | the pull request's merge base and head; on a push, the commit before it and the pushed commit | The revisions to compare. With only `base`, `head` is `HEAD`. |
| `formats` | `table` | Formats to write, separated by commas or spaces: `table`, `json`, `mermaid`, `markdown`, `sarif`, `ranges`, `codeql-ranges`, `pr-comment`. The table and the comment are always written. |
| `json-detail` | `summary` | `full` or `summary` (see [JSON detail](#json-detail)). |
| `fail-on` | none | `fail-on` conditions, separated by commas or spaces. |
| `comment` | `true` | Post the comment on pull requests, or update the one the action posted before. Without `pull-requests: write`, as on pull requests from forks, the action only warns. |
| `comment-author` | `github-actions[bot]` | The login `github-token` comments as. Only that author's marked comment is updated, so a comment someone else starts with the marker is never taken over. Set it for a personal access token or a GitHub App token. |
| `comment-key` | none | Letters, digits, dots, dashes and underscores that go into the comment's marker, so two uses of the action (say, for two ranges) keep separate comments. |
| `scip` | none | [SCIP](#output) indexes of the head revision to enrich the call graph with, separated by commas, spaces or line breaks. Paths are relative to the job's working directory. SCIP also refreshes concerns and enables concern grouping in the Action reports. |
| `scip-root` | the repository root | The repository directory every `scip` index's paths are relative to. |
| `sarif` | `false` | Write the SARIF log and upload it on pull requests (`github/codeql-action/upload-sarif`, category `flowdelta`). The upload uses the analyzed PR head or event merge commit. For other explicit targets, request `formats: sarif` to keep the log locally. |
| `working-directory` | `.` | The checked-out repository to analyze. |
| `github-token` | `github.token` | The token that downloads the release and posts the comment and SARIF. |

Its outputs are `exit-code`, `output-directory`, `table-file`, `comment-file`, `json-file`, `sarif-file` and `sarif-id` when code scanning accepts an upload. Each use of the action writes to a new directory under `RUNNER_TEMP`, so two uses in one job keep their own outputs. The action's first step, `action/validate.sh`, checks every input and the event before anything is installed. Its last step runs on every path, also when an earlier step failed. It sets `exit-code`, and the action ends with that status:

| `exit-code` | When |
|---|---|
| 64 | An input is invalid; the action refused it before installing anything. |
| 1 | flowdelta could not be installed. |
| the analyze step's status | The analyze step failed: 64 for an input it refused, 1 for a checkout it cannot analyze, such as a shallow one (check out with `fetch-depth: 0`). |
| flowdelta's status | Otherwise: 0, 1 for an error, 2 when a `fail-on` condition holds, or 64 for a usage error. A 0 becomes 1 when writing the step summary, commenting or uploading SARIF then fails. |

A comment refused with HTTP 403, as on pull requests from forks, is only a warning. The Action checks the live pull request head before writing a comment and skips a run superseded by a new head. An explicit revision range with its own `comment-key` can publish a historical report. Use the same PR-scoped concurrency group for workflows that write the same comment so their lookups and writes cannot overlap.

Inputs reach the action's scripts only through environment variables, revisions that start with `-` are refused, and every input (versions, switches, revisions, formats, conditions, author and key) is checked before anything is installed or run. `pull_request_target` is not supported: it runs with a write token, and analyzing a pull request means checking out its untrusted code. Use `pull_request`, where pull requests from forks get a read-only token and the comment step only warns.

## Quick start

```sh
swift build
swift run flowdelta analyze -C /path/to/repository BASE_REVISION HEAD
swift run flowdelta analyze -C /path/to/repository --format markdown -o flow-report.md BASE_REVISION HEAD
swift run FlowDeltaReference
```

The default CLI output is an entity triage table followed by per-function flow summaries. The table lists added, removed, modified, moved and renamed entities; it hides UNCHANGED rows unless you pass `--show-unchanged`. `--format json`, `mermaid`, and `markdown` produce portable evidence artifacts.

## Command line

```
flowdelta analyze [options] [<base> [<target>]]
flowdelta paths [REV…|--report F] [--function NAME] [--limit N] [--noise P] [--format text|markdown|json] [-o FILE]
flowdelta explain (--node ID | --function NAME | --at PATH:LINE [--base|--target]) [REV…|--report F]
                  [--coverage FILE]… [--coverage-format lcov|go] [--coverage-root PREFIX[=DIR]]… [--paths]
flowdelta interdiff <b1..h1> <b2..h2> | --from-report A.json --to-report B.json  [--all]
flowdelta stack [REV…|--report F] [--merge N,M]… [--move NAME:N|NAME:CONCERN-ID]… [--alignment files|hunks|mixed]
                [--script git|graphite] [--branch-prefix P]
flowdelta conflicts <A> <B> [--base REV] [--max-findings N] [--exit-code]
```

`analyze` is the default: `flowdelta BASE HEAD` runs `flowdelta analyze BASE HEAD`. A subcommand is recognized only as the first argument, so `flowdelta -C repo paths` analyzes a revision named `paths`; to analyze a revision named like a subcommand, write `flowdelta analyze paths`. `flowdelta help <subcommand>` describes each one.

### Revisions

- `<base> <target>` compares two commit-ishes; the target defaults to `HEAD`.
- `A..B` compares `A` with `B`, and `A...B` compares their merge base with `B`, as a pull request's diff does.
- `--staged` compares the base (default `HEAD`) with the index, `--unstaged` the index with the working tree, and `--worktree` the base with the working tree, untracked files included.
- `--report FILE.json` reads a report saved with `--format json` instead of analyzing.
- `-C` names the repository (default: the current directory), and `--jobs` caps how many files or functions are analyzed at once (default: the number of processors).

### Output

`--format` picks the format of standard output, or of `-o FILE`; each `--emit FORMAT=PATH` writes one more format to a file from the same analysis. The formats are `table` (the default), `json`, `mermaid`, `markdown`, and the interop formats `sarif`, `ranges`, `codeql-ranges` and `pr-comment` (see [Interop formats](#interop-formats)).

New report files written with `--output` or `--emit` are private to their owner. Replacing a regular file preserves its existing access permissions.

Three options shape a review; without them the table, Mermaid, and Markdown output is unchanged:

- `--noise hide-formatting|hide-cosmetic` shows formatting-only (and, for `hide-cosmetic`, optional-syntax) node changes as retained and says how many it hid. Equivalent rewrites such as `a += b` for `a = a + b` are never hidden.
- `--group-by-concern` orders the triage by concern group (behavioral groups joined by calls, name references, member uses that start or stop, and shared types; then renames, moves, and rewrites; then cosmetic changes) and notes a tangled revision that mixes behavioral concerns.
- `--walkthrough` appends ordered review steps with narration to table, Markdown, and JSON output. JSON then becomes `{"report": …, "walkthrough": […]}`.

Libraries get the same choices through `FlowDeltaExportOptions`, and the pure `FlowNoiseFilter`, `FlowWalkthrough`, and `RevisionFlowDeltaReport.concerns` APIs.

`analyze --paths` and `analyze --coverage FILE` (repeatable; `--coverage-format lcov|go`, otherwise detected) add a Paths or a Coverage section to table and Markdown output, and `appendices.paths` or `appendices.coverage` to JSON. `--coverage-root` is a prefix coverage files put before repository paths: the checkout's absolute path, or a Go module path. It repeats, and a coverage path takes the longest prefix that leads it; of two that lead as many folders, one that leads it as written wins over one that leads it only once its `\` separates folders, and then the first given. `PREFIX=DIR` reads the paths under `PREFIX` as paths in the repository directory `DIR`, such as `--coverage-root example.com/tools=tools` for a Go module in `tools/`, and matches them there only, never to another changed file by suffix. The value splits at its last `=`, so a `PREFIX` that holds `=` takes a trailing `=`, as in `--coverage-root /tmp/build=/project=`. Rust coverage works through lcov, such as `cargo llvm-cov --lcov` writes. Path JSON grows with every path step, so `--json-detail summary` matters there too.

Coverage must describe the target. A file whose coverage names a line past the end of the target text, or whose lcov line checksums (`lcov --checksum`, or coverage.py's) differ from the target's lines, is stale: its changes have unknown coverage, the file gets a `staleFile` diagnostic, and `explain` says why. Libraries can also stamp `CoverageData` with the `revision` it was recorded at, and each `FileCoverage` with the `sourceDigest` of its text (`FileCoverage.sourceDigest(of:)`), and FlowDelta checks those too.

`analyze --scip FILE` (repeatable) enriches the call graph with a [SCIP](https://github.com/scip-code/scip) index of the target revision, such as `scip-go` or `rust-analyzer scip .` writes:

- **Calls.** A verified target call becomes an `index` edge. FlowDelta replaces contradicted heuristic edges when the index accounts for their call sites. Concern grouping and gates use the enriched graph. Full JSON includes individual call edges.
- **Paths.** `--scip-root DIR` names the repository directory that the index's paths are relative to, such as the crate or module it was run in; by default that is the repository's root.
- **Stale indexes.** The index must describe the target revision. A document whose function definitions no longer spell their names where the index puts them is skipped with a warning on standard error. So is a document that the report has no target text for.
- **Languages.** Calls are read only from Go and Rust documents, whose parsed call sites confirm each indexed call. A document in any other language, such as one `scip-typescript` writes, is skipped with a warning on standard error.
- **Formats.** The wire reader uses no protobuf runtime. Go and Rust call enrichment runs on macOS and Linux. A saved summary report has no source text, so `--scip` needs a full report or revisions.

By default, the table written to standard output or `-o` is colored and fitted to the width only when standard output is a terminal:

- `--color auto|always|never` (default `auto`): `auto` colors only on a terminal, and never when `NO_COLOR` is set or `TERM` is `dumb`. `--emit` files are never colored.
- `--width N` fits the table to N columns, 0 for no limit. On a terminal the default is its width, then `COLUMNS`. `--emit` files are never cut.

### JSON detail

`--json-detail full|summary` (default `full`) applies to every JSON output. Full JSON holds every node, edge, graph, syntax tree and source, and runs to hundreds of megabytes: about 422 MB for `3af3d1d~1..3af3d1d` (14 files) and 1.09 GB for `c5bb248..ba43e54` (46 files). About three quarters of its bytes are pretty-print indentation, and most of the content is the entities' syntax trees. A summary keeps what a review or a gate reads and drops the rest: about 1.7 MB and 6.6 MB for those ranges, 250 and 165 times smaller. Use `--json-detail summary` in CI unless a later step needs the graphs.

A summary declares `"schemaVersion": 1` and `"detail": "summary"`, and records the `--noise` policy it was written under as `noisePolicy`. It keeps each file's entity changes and, per changed function, its counts, classifications, noise level, and the id, kind, label, state, base and target ranges, noise and causality of every node that is not retained, and the control and data edges that are not retained. A modified control edge also keeps its base side as `oldSource`, `oldTarget` and `oldLabel`, and a modified data edge as `oldSymbol`, `oldDefinition` and `oldUse`. These fields and `noisePolicy` are optional, so the schema is still version 1. Under `endpoints` it lists a stub (id, kind, label and ranges) of each retained node those edges leave or enter, so no kept edge dangles. It also keeps concerns, diagnostics, the walkthrough and appendices. It leaves out retained nodes and edges, the base and target graphs, syntax trees and sources.

Report and explanation JSON keep source positions as the model stores them, 0-based. A report's source locations give `line` and `utf16Column` beside `utf8Offset` and `utf16Offset`, and an explanation's `oldLine` and `newLine` are 0-based too. Everything written for people or other tools uses 1-based lines: the feature commands' text and Markdown, SARIF, `ranges`, `codeql-ranges` and `explain --at`.

`analyze --report` reads a summary back for table output with `--noise show-all`, without `--walkthrough`, `--paths` or `--coverage`, and checks `--fail-on`, with the same results as the full report. It reads back only a summary written with `--noise show-all`: one written under a policy that hides noise shows that noise as unchanged, so it is refused, as is a summary that does not record its policy (`ReportLoaderError.filteredSummary`). Write it again with `--noise show-all`. Anything else, and the `paths`, `explain`, `interdiff` and `stack` commands, needs a report saved with `--json-detail full`, and says so. Libraries write a summary with `FlowDeltaReportExporter.jsonSummary(_:options:appendices:)`, decode it as `FlowDeltaJSONSummary`, and rebuild a reduced report with its `report` property. Decoding a summary as `FlowDeltaJSONDocument` throws `FlowDeltaJSONDetailError.summary`.

### Gates and exit codes

`--fail-on CONDITION` (repeatable) exits with status 2 once every output is written, and names the tripped conditions on standard error. The `--noise` policy applies.

| Condition | Trips on |
|---|---|
| `added`, `removed` | An added or removed entity. |
| `modified` | A modified entity whose changes the noise policy does not hide entirely. Moves and renames do not count. |
| `affected` | A node still affected once the noise policy is applied. |
| `behavioral` | A behavioral concern, or, in a report without concerns, any change that can change behavior. |
| `tangled` | Two or more behavioral concerns. |
| `any` | Any of the above. |

| Status | Meaning |
|---|---|
| 0 | Success. |
| 1 | An error while loading, analyzing or writing, or a feature command's lookup that matches nothing or several things (the candidates go to standard error). |
| 2 | A `--fail-on` gate that tripped, or `conflicts --exit-code` with findings, after every output is written. |
| 64 | A usage error. |

### Timings

`--timings` writes each stage's wall time, in milliseconds, to standard error as one JSON object, such as `{"analysis":405.2,"concerns":26.8,"firstFunctionDelta":326.9,…}`:

| Key | Stage |
|---|---|
| `loadRevisions` | Reading both revisions from Git. |
| `analysis` | The whole analysis. |
| `parseAndTriage` | From the start of the analysis until the last file is triaged. |
| `firstFunctionDelta` | From the start of the analysis until the first function delta is ready; absent when there is none. |
| `functionDeltas` | From then until every function delta, and the call graph built alongside, is done. |
| `concerns` | From then until the report and its concerns are assembled. |
| `render` | Rendering every output. |
| `write` | Writing them. |
| `total` | The whole run. |
| `readReport` | Reading `--report`, when it is given; there is no analysis then. |
| `changedPaths` | Asking Git for the changed paths, when a `ranges` or `codeql-ranges` output is written. |

### Feature commands

- `paths` lists the execution paths each changed function adds, removes or changes. Paths come from the syntax alone, so some may be infeasible at run time.
- `explain` says why a node, a function or a source line is in the delta: its triggers, causality and, with `--coverage`, whether tests run it.
- `interdiff` compares two iterations of a change, such as before and after a force-push, with range-diff markers. Saved reports (`--from-report`, `--to-report`) are compared without Git, so a function a rebase renamed or moved is followed only in the range form.
- `stack` plans a change as a stack of smaller branches, one per concern. Slices are numbered bottom first, and `--merge` and `--move` name them by the numbers of the plan before any edits, or by the concern IDs its JSON lists (`--move NAME:CONCERN-ID`). A slice lands after the slices it depends on:
  - **Required edges.** A callee lands before its new caller (`call`). A caller that stops calling a removed function lands before the removal (`removedCall`). Two changes that share a member, which one adds, changes or removes and the other uses, are ordered by `member`: the definition first, or the reader that stops using a removed member first. A body-only change orders nothing (see [Trust and limits](#trust-and-limits)).
  - **Preferred edges.** A name a slice's new body references lands first when the order allows (`reference`).

  `--script` prints a POSIX `sh` script and never runs it; the script needs a file-aligned plan and committed revisions, refuses to run over uncommitted changes, and never pushes.
- `conflicts` previews where two branches' changes may interact once merged. Findings are prompts to read code together; they never decide how a merge turns out.

Feature commands write text, Markdown or JSON. `explain --at` takes `PATH:LINE`; a column is a usage error. `conflicts` and `interdiff` exit 1 when one of the analyses they compare failed, after writing their output; for `conflicts` that wins over `--exit-code`.

## Interop formats

| Format | Output |
|---|---|
| `sarif` | A SARIF 2.1.0 log for code scanning: at most one note per changed function (`FD1001` changed nodes, `FD1002` only affected nodes) and one `FD1003` for a tangled revision, located in the target revision with a code flow per trigger. |
| `ranges` | The target lines the revision changed, as JSON, for tools that limit their work to a diff. `--range-scope changed` lists the lines of added and modified nodes, `impact` (the default) adds affected nodes, and `functions` lists whole changed functions. A changed function with no such lines lists its whole declaration. Any other changed declaration, such as a type or an extension, lists its first line and every line of its own that no nested declaration covers, even when only a member changed: blank lines and stored properties included. Changed lines outside every declaration, such as imports, come from the file's diff. Every scope lists target lines only, so removed nodes contribute no lines. A file changed with no known lines is listed whole, as `[0, 0]`. |
| `codeql-ranges` | The same ranges as a CodeQL data extension for diff-informed queries. Paths are joined to `--ranges-root`, the repository's top level as checked out where CodeQL runs; with `--report`, `--ranges-root` is required. |
| `pr-comment` | A GitHub pull request comment that starts with `<!-- flowdelta:pr-comment -->`, so a bot can find and update its earlier comment. It stays under GitHub's comment limit, and draws changed-scope Mermaid diagrams (`--mermaid-context`, `--mermaid-label-limit`). |

`--mermaid-scope changed` draws only changed and affected nodes with `--mermaid-context` hops of context, and folds the rest.

## Compatibility with 0.3

- **JSON:** every JSON document now declares `schemaVersion` (1) at its top level, beside the report's keys in the bare shape, so a plain `RevisionFlowDeltaReport` decoder still reads it. `FlowDeltaJSONDocument` reads JSON from 0.3 and earlier, which has no `schemaVersion`, and refuses a newer version. JSON may also carry an `appendices` object, and a summary adds `"detail": "summary"` (see [JSON detail](#json-detail)).
- **`MatchTier.signature`:** a new match tier for a declaration with the same kind, file, container and name whose parameter clause changed. Such a function is now MODIFIED with its flow delta instead of REMOVED plus ADDED. Exhaustive `switch` statements over `MatchTier` need the new case, and a 0.3 decoder cannot read reports that use it.
- **`FlowReviewPreferenceChange`:** new cases `collapseUnchanged(Bool)` and `showCoverage(Bool)`, and `FlowNodeCommand` gains `expandRegion`, `collapseRegion` and `explain`, appended in that order. Exhaustive `switch` statements need them. `FlowNodeMenuContext` gains `canExplain` (default `false`); when it is set, the menu offers Explain Change… right after Show Source.
- **`FlowExplainer.explain(node:in:of:)`:** new. It explains one node of a function delta the caller already holds, so a node ID that another function also has is not ambiguous. Pass the function and file as the report holds them, not filtered for noise.
- **CLI:** the table hides UNCHANGED rows unless you pass `--show-unchanged`, and on a terminal it is colored and fitted to the width. `analyze` is now a subcommand, and also the default, so 0.3 command lines still work unless their first argument is a revision named like a subcommand. Usage errors exit 64.
- **`UnifiedDiffParser`** moved from `FlowDeltaGit` to `FlowDeltaCore`.
- **Results:** a 0.4 report of the same revisions differs from a 0.3 one, by design:
  - changed signatures match as MODIFIED;
  - unchanged loop and switch joins stay retained;
  - decision, case and catch nodes compare by their header only. Swift `if`, `guard` and `while` nodes are labeled with their header text, and Go `if` and `switch` labels include their initializer;
  - Swift, TypeScript and JavaScript def-use come from syntax;
  - control `affected` follows control dependence;
  - behavior-preserving rewrites are `rewrite` noise;
  - a Go method on a receiver with several type arguments is named like `*Map[K, V].Get(...)`.

## Libraries

- `FlowDeltaCore`: the values, and pure computations over them.
  - **Values:** source, entity, syntax, CFG, delta, diagnostic, report and revision-spec (`RevisionSpec`) values.
  - **Graph analysis:** `FlowGraphAnalysis`, with dominators, control dependence, loops and regions.
  - **Review policies:** noise (`FlowNoiseFilter`), walkthroughs and triage.
  - **Feature documents:** coverage (`FlowCoverageReport`, with lcov and Go coverprofile parsers), path deltas (`FlowPathDeltaReport`), explanations (`FlowExplainer`), stack plans (`FlowConcernEditing`, `FlowStackPlanner`), and the interdiff and conflict preview documents.
  - **Review helpers:** region collapse (`FlowGraphCollapse`) and source gutter marks (`FlowSourceMarks`).
- `FlowDeltaAnalysis`: multi-language analysis, matched revision deltas, control and data causality, rewrite noise, concern grouping, and source-derived call graphs.
  - `FlowDeltaAnalyzer.analyze` runs serially. `analyzeConcurrently(_:limits:swiftExtensionScopes:maximumConcurrency:)` gives a byte-identical report by merging results in input order, and `analysisEvents(for:…)` streams each stage as it finishes.
  - `FlowInterdiffAnalyzer` compares two iterations of a change, and `FlowConflictAnalyzer` previews a merge.
- `FlowDeltaGit`: pluggable revision input with the default safe Git process provider. `RevisionSpecProvider` adds ranges, merge bases, the index and the working tree.
- `FlowDeltaLayout`: deterministic layered CFG layout and staged transition values.
  - **Long edges** are straightened into as few columns as their layers allow.
  - **Crossings.** Crossing reduction orders each layer. Each gap's horizontal runs get their own tracks, at least 8 pt apart. Nested back-edge lanes are ordered so they do not cross.
  - **Routes** never pass through a node they do not connect, never overlap an unrelated edge, and never bend on an unrelated route.
- `FlowDeltaUI`: AppKit graph/review/source views; no SwiftUI or WebKit.
- `FlowDeltaExport`: table, JSON (full and summary), Mermaid, and Markdown rendering; the SARIF, affected-ranges, CodeQL extension and pull request comment exporters; and the `--fail-on` gate.
- `FlowDeltaSCIP`: call-edge enrichment from SCIP indexes, such as `scip-go` and `rust-analyzer` write. `SCIPCallGraphEnricher` reads an index against the target text of the files it covers, and skips stale documents. The merge it shares with the IndexStore extension is `IndexedCallMerge`, in `FlowDeltaCore`. It is pure Swift, with no protobuf dependency.
- `Extensions/FlowDeltaIndexStore`: optional precise Swift call-edge enrichment from an existing IndexStoreDB index. It is a separate package so IndexStoreDB's revision-based dependency graph does not prevent exact semantic pins of the core package.

`FDFlowDeltaReviewView`, `FDFlowGraphView`, and `FDFlowSourceView` have Objective-C runtime names for thin host adapters. Package model APIs remain Swift-native.

## Trust and limits

Matching confidence is part of the model and exports. Nodes labeled `affected` carry causality links whose basis is explicitly `control`, `data`, or both:

- **Control.** A statement is affected through control when it is control dependent on a changed condition, case or catch. Being merely reachable after one is not enough: a statement after an `if` whose condition changed is not affected, but a statement after an early return added under an unchanged `if` is. A statement whose controlling decisions differ between the revisions is affected as `controlContext`.
- **Data.** A data link names its `symbol` and its `mechanism`: `definitionChanged`, `dependencyAdded`, `dependencyRemoved` or `dependencyChanged`.

Def-use is per statement and intraprocedural: it does not follow aliasing, fields or calls, and a Python name declared `global` or `nonlocal` is not treated as local.

Analysis has hard changed-file, blob, syntax-node, syntax-depth, flow-node, and flow-edge limits. A file or function can degrade to diagnostics while the remainder of the report stays usable. A file that fails on either side lists no entity changes, rather than listing the other side's entities as added or removed, and takes no part in the call graph or concerns. `stack` plans its change as an unanalyzed slice, `interdiff` leaves out its functions that only one iteration changes and names the file in a note, and `conflicts` says that its overlap is unknown. Only an exceeded limit is reported as `resourceLimit`; any other failure to analyze a file is `internalInvariant`.

The syntax-depth limit is 240 levels, `AnalysisLimits.maximumSyntaxDepth`, far deeper than hand-written code nests. A file nested deeper fails with `Could not analyze <path>: nestingLimitExceeded(limit: 240).`, the other files are still analyzed, and `flowdelta` writes its outputs and exits 1, as it does for any analysis error.

Concern grouping and stack ordering are heuristics, built from evidence in the syntax.

Rust is analyzed from syntax alone, without Cargo or the compiler:

- **Names.** Methods are named by their `impl` type, such as `Cart.add(...)`. A trait implementation's methods are named `<Cart as Display>.fmt(...)`, so two traits' `fmt` methods stay apart. A function in an inline `mod` is prefixed with the module's name.
- **Control flow.** `if`, `match` arms and guards, `loop`, `while`, `for`, labeled `break` and `continue`, `?`, `let … else`, and `panic!`, `unreachable!`, `todo!` and `unimplemented!` all shape the graph. Control flow in value position, such as `let x = match …`, stays one node, as Swift `if` expressions and TypeScript ternaries do.
- **Crates and modules.** Conventional Cargo targets have separate crate roots. Git comparisons also read package names and relevant `mod` declarations from each revision, including unchanged roots. A partial source comparison can still infer modules from paths such as `src/a.rs` and `src/a/mod.rs`. Calls resolve through module paths, `use` and glob imports, `Self`, and typed receivers. Custom target paths and Cargo configuration are outside the conventional layout model.
- **Macro changes.** FlowDelta compares opaque macro arguments and definitions as written. Whitespace, comments, and punctuation spacing inside them can affect expansion.
- **Not modelled.** Visibility (`pub`), `Deref`, trait default methods and calls made inside macro bodies are not modelled. Inline format arguments such as `{name}` do count as reads. Files named `tests.rs`, `*_test.rs` or `*_tests.rs` and files under `tests/` are tests; an inline `#[cfg(test)] mod tests` is not told apart from other code.

Member uses link one change to another in both. A member is a property, method, enum case or field. The rules:

1. **What links.** A change links to another when its body starts or stops reading `.name`, and the other change adds, changes or removes that member.
   - "Changes" means its signature or type changed. A change to its body or value alone is body-only.
   - In Python, TypeScript and JavaScript, a plain assignment to `.name` is a write, not a read. In Swift, Go and Rust an assignment counts as a read, because the member must already be declared.
2. **Typed receivers.** A typed receiver links only to its own type, body-only changes included. These are typed receivers:
   - `self`, `this`, `Self` and `cls`, and a Go method's receiver;
   - a type name or a Swift typealias of one;
   - a constructor call, such as `Renderer()`;
   - a call to a function the analyzed files declare to return the type;
   - a variable named after the type, such as `cart` for `Cart`.
3. **Other variables.** Any other receiver links only when the member is new, or gone, by name everywhere in the analyzed files. That means one type declares it, on both sides, counting unchanged code, and its name is not on a list of common names, which compares case-insensitively. A body-only change never links this way.

   A Swift implicit member, such as `.python`, links to the reader's own type or to the type it names. Failing that, it links by this rule, and only to a type both sides declare.
4. **No type.** These receivers name no type: subscript and other call results, imported modules, `super`, keywords, and well-known globals such as `console`, `Math`, `os` and `fmt`. Links stay within one language; TypeScript and JavaScript count as one.
5. **Stack plans.** Every link except a body-only one is a required `member` edge. The change that adds or changes the member lands first. When the member is removed, the reader that stops using it lands first. A body-only link joins concerns but orders no slices. Slices whose required edges form a cycle collapse into one.

Analyzed reports save versioned `concernTypeScopes` so `HeuristicConcernGrouper` can reuse them after a JSON round trip. In Swift, compare the report's `concernScopeVersion` with `RevisionFlowDeltaReport.currentConcernScopeVersion` to identify older resolver versions. Report equality and hashing include the saved scopes and their version. Version 2 includes branch-aware Swift extension lookup and improved nested scope resolution. Regrouping still trusts saved version 1 scopes. If a version 1 report was affected by an earlier Swift extension resolution bug, reanalyze the comparison with its original bindings and supplemental snapshots.

Regrouping older reports recovers missing scopes or scopes from the earlier unversioned Swift extension lookup using the default parser limits. When recovery fails for a declaration, regrouping keeps any saved scope. Parser warnings describe individual parse attempts, and retries can reuse cached deterministic failures. Scope recovery can log per-file missing-scope counts at debug level during a regroup that is later cancelled. When regrouping completes with saved fallback scopes, it logs one notice with the number of affected files and declarations, with per-file details at debug level in path order. Use `FlowDeltaReportExporter.json(_:)` or a JSON encoder with sorted keys for byte-based cache keys.

Swift extensions inherit type parameters when their nominal declaration is identified in the same file. Hosts with compiler-resolved cross-file relationships can pass a `SwiftExtensionScopeContext` to `FlowDeltaAnalyzer.analyze(_:limits:swiftExtensionScopes:)`. Use the exact `comparison.target` identity as the context’s `targetRevision`. A mismatch is logged when bindings are supplied, and analysis uses same-file lookup. Provide each binding’s target path and zero-based UTF-8 offset of the declaration name. For qualified names, use the start of the first component. Supply matching target snapshots for declarations outside the comparison. Supplemental files are loaded within the analysis limits as needed by changed bodies and contribute scopes without adding files to the report.

Analysis and revision loading are cancellable. Cancelling the task that runs `FlowDeltaAnalyzer.analyze` stops it at the next file, entity, or function, and cancelling `GitCLIRevisionProvider.comparison` terminates the running `git` process, killing it if it is still running two seconds after SIGTERM. Both then throw `CancellationError`, so hosts should treat that error as "superseded" rather than as a failure.

Use `try report.with(concerns: grouper.regroupedConcerns(for: report))` to attach concerns after a successful regroup. If the task is cancelled, `regroupedConcerns(for:)` stops new legacy recovery work at the next file boundary and throws `CancellationError`. Keep the original report when handling cancellation to preserve its optional concerns. A successful regroup with zero concerns returns an empty list. The nonthrowing `concerns(for:)` convenience method returns the report's saved concerns on cancellation, or an empty list if the report has none.

See [PLAN.md](PLAN.md) for the current architecture, milestone status, and release gate. Implementation decisions and validation evidence are recorded in [notes](notes/).

## Embedding

`FlowDeltaReviewView` (`FDFlowDeltaReviewView` in Objective-C) is the review a host embeds. Call `display(_:)` with a `RevisionFlowDeltaReport`, then drive it with `setPresentation(_:)` (delta, before/after, calls), `setSlice(_:)` (forward, backward, or nil), `selectTriageRow(_:)` and `selectGraphNode(withStableID:)`. `state` reports the presentation, slice, selected function and selected node.

Set `delegate` to a `FlowDeltaReviewViewDelegate` to observe rendered state through `didChange`. The cause is `.user` for controls, navigation, menus and keys, or `.host` for API calls and `display(_:)`. Save explicit presentation, slice, noise, grouping, Collapse Unchanged and Coverage choices from `didChoose`, which follows any state callback for the action and fires even when visible state stays the same. An armed slice can wait for a node selection or a return to Delta on the same function. If you subclass a delegate, implement `didChoose` in the class that declares protocol conformance so subclasses can override it. The delegate can also append items to graph node context menus. Copy Label and Copy Location write to `pasteboard` (the general pasteboard by default).

`setNoise(_:)` hides formatting or all cosmetic node changes (`hiddenNoiseCount` says how many), `setGroupsByConcern(_:)` groups triage by concern, and `startWalkthrough()`, `showNextWalkthroughStep()`, `showPreviousWalkthroughStep()` and `endWalkthrough()` drive the walkthrough. `state` includes the noise level, grouping and current walkthrough step.

The graph pane starts with about 62% of the width it shares with the source pane, and takes the width a growing window adds while the triage list and the source pane keep theirs. A divider the reviewer drags stays where they put it. Before / After splits the graph pane evenly between the base and target graphs and fits each graph into its half, never above actual size; returning to Delta restores the Delta graph's zoom.

A bar over the graph pane holds the overlay controls, zoom and Fit:

- **Collapse Unchanged** collapses the fully unchanged regions of the Delta graph into summary nodes. `setCollapsesUnchanged(_:)` sets it from the host.
- **Paths** lists the function's changed execution paths to highlight one. It stays disabled until the review has paths. It keeps a fixed width and cuts a long path title in the middle; the whole route is in its tooltip and accessibility value. Path titles are plain text here, while the CLI and reports keep their code spans.
- **Coverage** marks changed nodes that no test runs. It is enabled once the review has coverage; `setShowsCoverage(_:)` keeps a saved choice until then.
- **Zoom Out** and **Zoom In** step the zoom, as ⌘− and ⌘+ do.
- **Fit** scales each whole graph into its pane, up to 200%, and keeps it fitted as the pane resizes until the reviewer zooms. Large graphs can fit below 25%.

`state` includes `collapsesUnchanged`, `showsCoverage` and `highlightedPathID`, each nil while off, so state saved by 0.3 hosts restores with the overlays off. Restore saved overlays with the two setters.

**Collapse Unchanged** folds each maximal region of unchanged control flow into one summary node:

- **What qualifies.** A loop, `if`, `switch`, `do` or `try` with at least three nodes. Every node must be retained and free of noise, and so must every edge between them. The entry and the exits never fold.
- **How it reads.** The summary's label names the construct, such as "for …". It draws its node count inside its card, under the label, and VoiceOver reads it as, for example, "Collapsed: for loop, 7 unchanged nodes".

To expand a summary, press Return on it, double-click it, choose Expand Region from its menu, or use its accessibility action. Collapse Region folds an expanded region again. Expanded regions stay open for that function until you turn Collapse Unchanged off or show another function. The selection, the walkthrough step and a highlighted path are never collapsed. Under Reduce Motion, expanding is not animated.

To fill the **Paths** pop-up, call `setPathReport(FlowPathDeltaReport(report: FlowNoiseFilter.apply(view.noise, to: report)))`. Choosing a path highlights its nodes and edges, and clears any slice. `setHighlightedPath(_:)` restores a saved path; call it after the paths are supplied and the function is shown.

`setCoverage(FlowCoverageReport(report:provider:))` enables the **Coverage** toggle. While it is on, changed nodes that no test covers get an "untested" badge, and the toggle reads "Coverage (N untested)".

The source pane shows the target source, except for a removed function: that opens in the base source, titled "Base source", scrolled to the function. The source pane has a change gutter. It marks added, removed (a wedge between lines), modified and affected lines, plus untested lines while Coverage is on. Each mark has a shape as well as a color, and its own accessibility text.

A graph opens on its leading edge when its entry and its first change, or the selection, still show in full there; otherwise it centers the entry. Delta and Before/After don't draw an Error Exit that no edge reaches. A path or slice dims the nodes outside it. Dimmed nodes stay opaque, blended toward the canvas, and their labels keep a contrast of at least 3:1. When the function header runs out of room, the title truncates first, with its whole text in its tooltip. The legend drops its words, keeping its swatches, only after that.

Graphs zoom from 25% to 200% with a trackpad pinch or, while focus is inside the review, ⌘+ (or ⌘=), ⌘− and ⌘0 (actual size). Hosts can call `zoomIn()`, `zoomOut()`, `zoomToActualSize()` and `zoomToFit()`, and read `graphMagnification`. The graph panes keep their scrollers up unless the system shows overlay scroll bars.

The review view adopts the Aqua appearance by default, even inside a Dark Mode window. A host can allow Dark Aqua by setting `appearance` itself, to Dark Aqua or to `nil` to follow its window: the Snow Leopard chrome, graph nodes, legend and source pane all have light and dark colors, and the function header and the graph bar draw in system colors.

Node context menus offer these commands:

- Show Source, then Explain Change… on control-flow nodes in Delta and Before/After;
- Forward or Backward Slice from Here, and Clear Slice (delta presentation only);
- Copy Label and Copy Location;
- Review Function, for call nodes;
- Expand Region or Collapse Region, while Collapse Unchanged is on.

An armed slice pauses during a walkthrough and resumes when the review shows its original function in Delta after Done. Done leaves the last function visible. Choosing Forward or Backward Slice from Here ends the walkthrough and draws the requested slice immediately.

Keys in the focused graph:

- The arrow keys, Home and End move between nodes.
- Return expands a selected summary, or shows the selected node's source.
- ⌘I explains the selected node.
- When Slice controls are available, Space toggles the slice and Escape clears it.

Tab moves through the whole review in visual order:

1. the header controls;
2. the tangled and walkthrough bars;
3. the triage list;
4. Presentation, Slice and Slice Direction;
5. the graph bar: Collapse Unchanged, Paths, Coverage, Zoom Out, Zoom In and Fit;
6. the graph, or both graphs in Before/After;
7. the source.

Tab from the source returns to the header controls, so the loop closes. AppKit skips hidden and disabled controls, and skips buttons unless Full Keyboard Access is on.

When the host has not set the window's `initialFirstResponder`, the review sets it to the triage list. Otherwise, a window shown for the first time would replace the review's loop with one of its own. A host that turns on `autorecalculatesKeyViewLoop` has its loop rebuilt by AppKit instead, in AppKit's own order.

Accessibility identifiers:

| Identifier | Element |
|---|---|
| `FlowDelta.Review` | The review view |
| `FlowDelta.Review.Revisions`, `.Summary` | Header labels |
| `FlowDelta.Review.Triage`, `.TriageGroup.<row>` | Triage table and its group heading rows |
| `FlowDelta.Review.Function` | Selected function label |
| `FlowDelta.Review.Presentation` | Delta / Before & After / Calls control |
| `FlowDelta.Review.Slice`, `.SliceDirection` | Slice checkbox and direction control |
| `FlowDelta.Review.Graph`, `.ComparisonGraph` | Main graph and, in before/after, the target graph, read as groups named "Flow graph" and "Target flow graph" |
| `FlowDelta.Review.GraphRegion.<regionID>` | A drawn, uncollapsed region of a graph, read as a group |
| `FlowDelta.Review.CollapseUnchanged`, `.Paths`, `.Coverage` | Overlay controls in the graph bar |
| `FlowDelta.Review.ZoomOut`, `.ZoomIn`, `.Fit` | Zoom and Fit buttons in the graph bar |
| `FlowDelta.Review.Legend` | Graph legend |
| `FlowDelta.Review.Source`, `.SourceGutter` | Source text view and its change gutter |
| `FlowDelta.Review.Noise`, `.HiddenNoise` | Noise pop-up and the "N hidden — Show" link |
| `FlowDelta.Review.GroupByConcern` | Group by Concern checkbox |
| `FlowDelta.Review.TangledBanner`, `.TangledBanner.Message`, `.TangledBanner.Group` | Tangled revision banner, its message and its Group by Concern button |
| `FlowDelta.Review.Walkthrough` | Walkthrough button |
| `FlowDelta.Review.WalkthroughBar`, `.Walkthrough.Previous`, `.Walkthrough.Next`, `.Walkthrough.Step`, `.Walkthrough.Narration`, `.Walkthrough.Done` | Walkthrough bar and its controls |
| `FlowDelta.Review.NodeMenu.<command>` | Node context menu items, e.g. `forwardSlice` |
| node stable ID | Each graph node (an accessibility button) |
| `FlowDelta.Review.Explanation`, `.Explanation.Node.<deltaID>`, `.Explanation.Copy` | Explain popover, its lines that name a node, and its Copy button |

How VoiceOver and other assistive apps read a graph:

| Element | How it reads |
|---|---|
| Graph | A group named "Flow graph" ("Target flow graph" for the target side of Before/After). Nodes read top to bottom by layout rank, then left to right, then in source order. |
| Region | Each region that is drawn and not collapsed is a group, `FlowDelta.Review.GraphRegion.<regionID>`. Its label gives the construct, the size and the changes, such as "for loop, 6 nodes, 2 changed". A collapsed summary reads as one node inside the region that holds it. Before/After groups each side by its own regions. |
| Node | A button whose identifier is its stable ID. Its actions are Press (select), Show Menu and Explain. A summary node has only "Expand <construct>", such as "Expand for loop". |
| Rotors | Added, Removed, Modified and Affected on a delta graph. Untested appears while Coverage is on and some changed node is untested or partly tested. Rotors move in reading order in both directions and stop at the first and last result. Moving to a result changes nothing until VoiceOver focuses it, which selects it as a click would. A search from a region group starts at the group. Hidden noise is drawn unchanged, so it is never Modified. |
| Shortcuts | ⌘I explains the selected node of the focused graph. Escape closes the Explain popover and returns focus to the graph. ⌘+ (or ⌘=), ⌘− and ⌘0 zoom. |

**Explain Change…** opens a popover beside the node. You can open it from the node menu, with ⌘I, or with the Explain accessibility action, and it works in Delta and Before/After.

The popover shows the same explanation as `flowdelta explain`, under the review's noise policy and with any coverage and paths the host set:

- the node's state and match;
- its noise;
- its causes, back to the triggers;
- what it affects;
- its slices, coverage (and why it is unknown), changed paths and walkthrough steps.

A line that names a node is a button that selects that node, expanding a collapsed region if needed. The other lines are selectable text, and Copy copies the whole explanation as text.

## Development

```sh
swift test
swift build -c release
swift test --package-path Extensions/FlowDeltaIndexStore
scripts/run_pinned_tool.sh swiftformat --lint .
scripts/run_pinned_tool.sh swiftlint lint --strict
```

Coverage is enforced from an Xcode result bundle with `scripts/check_coverage.py <result.xcresult>` and ratcheted with `--record-improvements`.

Release gates, which CI also runs:

```sh
python3 -I scripts/perf_gate.py --report-only   # medians of 5 release --timings runs against scripts/perf-budget.json
python3 -I scripts/test_perf_gate.py      # its unit tests, with fake timings
scripts/determinism_digests.sh OUT_DIR    # SHA-256 of the full and summary JSON of the acceptance ranges
scripts/check_determinism.sh 3af3d1d~1 3af3d1d c7a44c1~1 c7a44c1   # identical JSON across processes
action/test.sh .build/release/flowdelta   # the GitHub Action's scripts, with a fake gh
```

`perf_gate.py` checks three medians on `3af3d1d~1..3af3d1d` (14 files) and `c5bb248..ba43e54` (46 files): parse and triage per file (budget: under 200 ms), the time from the start of the analysis to the first function delta, and the wait for that delta once every file is triaged (under 250 ms). The first delta comes only after the last file is triaged, so its time is about the whole parse and triage plus that wait, and its budget has to cover triaging every file of the range: the plan's 1 s for the 14-file range, and 2 s for the 46-file one, which takes about 0.5 s locally and about 0.75 s on a 3-vCPU runner.

The budgets are for one machine, the `machine` in `perf-budget.json` (`macos-15`). On pull requests the `performance` job in `verify.yml` only reports, in its step summary, and saves its medians as the `perf-medians` artifact; `release.yml` enforces the budgets, in a dry run too. `--record-improvements` lowers a budget to its median times the headroom, never below the metric's floor and never upwards, and only with medians from that machine: `--machine macos-15` when running there, or `--medians perf-medians.json` from the artifact. The ratchet never lowers a limit below 1 ms.

`perf_gate.py` refuses, with a `PerfGateError`:

- medians that do not name exactly the budget's ranges;
- a `runs` that is not a whole number of at least 1, or a `warmup` that is not a whole number of at least 0. The `determinism` job in `verify.yml` compares the digests from macOS and Linux, and `action-test.yml` runs the action, built from source, on pull requests.

Pushing a `v*` tag that matches `FlowDeltaVersion.current` runs `release.yml`, which builds the static Linux binaries with the Static Linux SDK and the macOS binary, smoke-tests them (the Linux ones in Alpine too), checks the performance budgets, and publishes them with `SHA256SUMS` and build provenance. Running the workflow by hand is a dry run that publishes nothing.

IndexStoreDB enrichment is optional and degrades to source-derived call edges. Consumers that deliberately adopt `Extensions/FlowDeltaIndexStore` configure an existing Swift index with `FLOWDELTA_INDEXSTORE_PATH`, a writable `FLOWDELTA_INDEXDATABASE_PATH`, and the active toolchain's `FLOWDELTA_LIBINDEXSTORE_PATH`.

For an index built in a different checkout, set both `FLOWDELTA_INDEXED_SOURCE_ROOT` and `FLOWDELTA_LOCAL_SOURCE_ROOT` to absolute paths, or provide an `IndexStoreSourcePathMapping` in `IndexStoreConfiguration`. Pass local paths when enriching the graph and use source files from the indexed revision. Initialize a fresh IndexStoreDB database when changing the mapping.

## Requirements

- Swift 6.2 or newer to build.
- The CLI and the libraries other than `FlowDeltaUI`: macOS 15 or newer on arm64, or Linux on x86_64 or arm64.
- `FlowDeltaUI` and the reference app: macOS 15 or newer on arm64.
- Git 2.30 or newer at run time.

FlowDelta is licensed under LGPL-3.0. Linking it into a GPLv2-only application is formally incompatible according to the FSF; embedders make that decision for their own distribution.
