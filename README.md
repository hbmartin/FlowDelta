# FlowDelta

FlowDelta is a deterministic Swift library and CLI for explaining how a Git change alters program control and data flow. It parses Swift, TypeScript/JavaScript, Python, and Go into normalized syntax trees; matches declarations and syntax across revisions; constructs statement-level control-flow graphs; and renders matched graph deltas with native AppKit.

Every language also includes intraprocedural def-use deltas, explicitly basis-labeled data-context impact, and backward slicing. Swift and TypeScript/JavaScript read definitions and uses lexically; Python and Go read them from syntax-tree binding rules. Source-derived call neighborhoods are always available and can be enriched for Swift by the separately resolved IndexStoreDB extension.

## Quick start

```sh
swift build
swift run flowdelta -C /path/to/repository BASE_REVISION HEAD
swift run flowdelta -C /path/to/repository --format markdown -o flow-report.md BASE_REVISION HEAD
swift run FlowDeltaReference
```

The default CLI output is an entity triage table followed by per-function flow summaries. `--format json`, `mermaid`, and `markdown` produce portable evidence artifacts.

New report files written with `--output` or `--emit` are private to their owner. Replacing a regular file preserves its existing access permissions.

Three options shape a review; without them the table, Mermaid, and Markdown output is unchanged:

- `--noise hide-formatting|hide-cosmetic` shows formatting-only (and, for `hide-cosmetic`, optional-syntax) node changes as retained and says how many it hid. Equivalent rewrites such as `a += b` for `a = a + b` are never hidden.
- `--group-by-concern` orders the triage by concern group (behavioral groups joined by calls, name references, and shared types; then renames, moves, and rewrites; then cosmetic changes) and notes a tangled revision that mixes behavioral concerns.
- `--walkthrough` appends ordered review steps with narration to table, Markdown, and JSON output. JSON then becomes `{"report": …, "walkthrough": […]}`.

Libraries get the same choices through `FlowDeltaExportOptions`, and the pure `FlowNoiseFilter`, `FlowWalkthrough`, and `RevisionFlowDeltaReport.concerns` APIs.

## Libraries

- `FlowDeltaCore`: source, entity, syntax, CFG, delta, diagnostic, and report values.
- `FlowDeltaAnalysis`: multi-language analysis, matched revision deltas, data causality, and source-derived call graphs.
- `FlowDeltaGit`: pluggable revision input with the default safe Git process provider.
- `FlowDeltaLayout`: deterministic CFG layout and staged transition values.
- `FlowDeltaUI`: AppKit graph/review/source views; no SwiftUI or WebKit.
- `FlowDeltaExport`: table, JSON, Mermaid, and Markdown rendering.
- `Extensions/FlowDeltaIndexStore`: optional precise Swift call-edge enrichment from an existing IndexStoreDB index. It is a separate package so IndexStoreDB's revision-based dependency graph does not prevent exact semantic pins of the core package.

`FDFlowDeltaReviewView`, `FDFlowGraphView`, and `FDFlowSourceView` have Objective-C runtime names for thin host adapters. Package model APIs remain Swift-native.

## Trust and limits

Matching confidence is part of the model and exports. Nodes labeled `affected` carry causality links whose basis is explicitly `control`, `data`, or both. Def-use is per statement and intraprocedural: it does not follow aliasing, fields or calls, and a Python name declared `global` or `nonlocal` is not treated as local.

Analysis has hard changed-file, blob, syntax-node, flow-node, and flow-edge limits. A file or function can degrade to diagnostics while the remainder of the report stays usable. Only an exceeded limit is reported as `resourceLimit`; any other failure to analyze a file is `internalInvariant`.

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

A bar over the graph pane holds the overlay controls and Fit:

- **Collapse Unchanged** collapses the fully unchanged regions of the Delta graph into summary nodes. `setCollapsesUnchanged(_:)` sets it from the host.
- **Paths** lists the function's changed execution paths to highlight one. It stays disabled until the review has paths.
- **Coverage** marks changed nodes that no test runs. It is enabled once the review has coverage; `setShowsCoverage(_:)` keeps a saved choice until then.
- **Fit** scales each whole graph into its pane, up to 200%, and keeps it fitted as the pane resizes until the reviewer zooms. Large graphs can fit below 25%.

`state` includes `collapsesUnchanged`, `showsCoverage` and `highlightedPathID`, each nil while off, so state saved by 0.3 hosts restores with the overlays off. Restore saved overlays with the two setters.

Graphs zoom from 25% to 200% with a trackpad pinch or, while focus is inside the review, ⌘+ (or ⌘=), ⌘− and ⌘0 (actual size). Hosts can call `zoomIn()`, `zoomOut()`, `zoomToActualSize()` and `zoomToFit()`, and read `graphMagnification`. The graph panes keep their scrollers up unless the system shows overlay scroll bars.

The review view adopts the Aqua appearance by default, even inside a Dark Mode window. A host can allow Dark Aqua by setting `appearance` itself, to Dark Aqua or to `nil` to follow its window: the Snow Leopard chrome, graph nodes, legend and source pane all have light and dark colors, and the function header and the graph bar draw in system colors.

Node context menus offer Show Source, Forward or Backward Slice from Here and Clear Slice (delta presentation only), Copy Label and Copy Location, and Review Function for call nodes. An armed slice pauses during a walkthrough and resumes when the review shows its original function in Delta after Done. Done leaves the last function visible. Choosing Forward or Backward Slice from Here ends the walkthrough and draws the requested slice immediately. In the focused graph, the arrow keys, Home and End move between nodes, and Return shows the selected node's source. When Slice controls are available, Space toggles the slice and Escape clears it. Tab moves from the triage list through the enabled graph controls, the graph, and the source.

Accessibility identifiers:

| Identifier | Element |
|---|---|
| `FlowDelta.Review` | The review view |
| `FlowDelta.Review.Revisions`, `.Summary` | Header labels |
| `FlowDelta.Review.Triage` | Triage table |
| `FlowDelta.Review.Function` | Selected function label |
| `FlowDelta.Review.Presentation` | Delta / Before & After / Calls control |
| `FlowDelta.Review.Slice`, `.SliceDirection` | Slice checkbox and direction control |
| `FlowDelta.Review.Graph`, `.ComparisonGraph` | Main graph and, in before/after, the target graph |
| `FlowDelta.Review.CollapseUnchanged`, `.Paths`, `.Coverage` | Overlay controls in the graph bar |
| `FlowDelta.Review.Fit` | Fit button in the graph bar |
| `FlowDelta.Review.Source` | Source text view |
| `FlowDelta.Review.Noise`, `.HiddenNoise` | Noise pop-up and the "N hidden — Show" link |
| `FlowDelta.Review.GroupByConcern` | Group by Concern checkbox |
| `FlowDelta.Review.TangledBanner`, `.TangledBanner.Message`, `.TangledBanner.Group` | Tangled revision banner, its message and its Group by Concern button |
| `FlowDelta.Review.Walkthrough` | Walkthrough button |
| `FlowDelta.Review.WalkthroughBar`, `.Walkthrough.Previous`, `.Walkthrough.Next`, `.Walkthrough.Step`, `.Walkthrough.Narration`, `.Walkthrough.Done` | Walkthrough bar and its controls |
| `FlowDelta.Review.NodeMenu.<command>` | Node context menu items, e.g. `forwardSlice` |
| node stable ID | Each graph node (an accessibility button) |

## Development

```sh
swift test
swift build -c release
swift test --package-path Extensions/FlowDeltaIndexStore
scripts/run_pinned_tool.sh swiftformat --lint .
scripts/run_pinned_tool.sh swiftlint lint --strict
```

Coverage is enforced from an Xcode result bundle with `scripts/check_coverage.py <result.xcresult>` and ratcheted with `--record-improvements`.

IndexStoreDB enrichment is optional and degrades to source-derived call edges. Consumers that deliberately adopt `Extensions/FlowDeltaIndexStore` configure an existing Swift index with `FLOWDELTA_INDEXSTORE_PATH`, a writable `FLOWDELTA_INDEXDATABASE_PATH`, and the active toolchain's `FLOWDELTA_LIBINDEXSTORE_PATH`.

## Requirements

- Swift 6.2 or newer
- macOS 15 or newer
- arm64

FlowDelta is licensed under LGPL-3.0. Linking it into a GPLv2-only application is formally incompatible according to the FSF; embedders make that decision for their own distribution.
