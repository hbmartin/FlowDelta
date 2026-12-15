# GitX integration follow-ups

Date: 2026-12-15

This note records gaps that GitX found while adopting FlowDelta `main` (from `2f68c66`, with #83). None of them blocks GitX. Each is something FlowDelta could change upstream so that hosts with their own revision provider don't have to work around it. GitX keeps its own provider because it bounds every Git read; see GitX's ADR 0007.

## Go: `goModuleName` reads go.mod by words

`GitComparisonPlan.goModuleName(in:)` (`Sources/FlowDeltaGit/GitComparisonPlan.swift`) splits each line on whitespace. It takes the first line whose first word is `module`, and trims `"` and `` ` `` from both ends of the second word. The Go command reads go.mod with the lexer in `golang.org/x/mod/modfile`. The two disagree on valid files: each row below was checked with `go mod edit -json` (Go 1.27.5).

| go.mod | Go reads | `goModuleName` returns |
| --- | --- | --- |
| `module (` / `example.com/m` / `)` | `example.com/m` | `(` — wrong import paths such as `(/pkg` |
| `module(` / `"example.com/m"` / `)` | `example.com/m` | nil |
| `module example.com/m// c` | `example.com/m` | `example.com/m//` |
| `module "example.com/m"//c` | `example.com/m` | `example.com/m"//c` |
| `module "example.com/m"` | `example.com/m` | `example.com/m` |

It also accepts some files that Go refuses:
- a backquoted path (Go reserves backquotes);
- a repeated `module` statement;
- a `module` line without a path, followed by a later one.

GitX's `HistoryFlowGoModules.moduleName(in:)` (GitXCore) now has a small lexer that follows modfile:
- `//` comments end a word;
- `module ( … )` blocks are read, and other verbs' blocks are skipped;
- double-quoted paths are unquoted as `strconv.Unquote` does;
- a directive Go refuses gives nil.

Its tests list the forms. FlowDelta could adopt the same rules, or share one implementation with GitX.

## Coverage

- **Staleness.** `FlowCoverageReport` marks a file as stale only when its coverage names a line past the end of the target text. Coverage that was recorded before a smaller edit maps silently onto the wrong lines. LCOV `DA` records can carry a per-line checksum (`DA:<line>,<hits>,<checksum>`), which `LCOVParser` reads and drops. Comparing those checksums with the target text would catch most stale reports.
- **No revision.** `CoverageData` doesn't say which revision it describes. A host builds `FlowCoverageReport(report:coverage:options:)` from the displayed report, so the base and target check in `displayedCoverage` always passes, and the host must decide whether the coverage fits. GitX attaches coverage only when the target is HEAD, the index or the working tree. An optional stamp on `CoverageData`, such as a commit or content hashes, would let FlowDelta decide, and say why in the Explain popover.
- **One root.** `FlowCoverageOptions.root` takes a single prefix. A Go repository with several modules needs one root per module path, and a monorepo LCOV report can mix absolute paths from different checkouts. A list of roots, or a resolver closure, would cover both.
- **Availability for hosts.** The Coverage toggle enables itself when `displayedCoverage` is non-nil, but hosts can't read that value. A host menu item such as GitX's View ▸ Flow Review ▸ Show Coverage has to repeat the check. A public `hasCoverage`, or a delegate callback when availability changes, would keep the two in step.

## Host providers

- **Unified diffs.** The gutter and the stack planner now read `FileComparison.unifiedDiff`. Only `GitCLIRevisionProvider` as a whole produces them: `GitComparisonPlan.unifiedDiffs(for:)` and its command (`diff -U0 --no-color --no-ext-diff --no-textconv --find-renames`) are internal. GitX copied the command, and diffs an untracked file with `git diff --no-index` against `/dev/null`, as FlowDelta does. A public helper that builds the arguments for a pair of endpoints and paths, or a documented contract for the field (one file, zero context lines, headers optional), would keep hosts consistent when the command changes.
- **`package`-only snapshot fields.** `SourceSnapshot`'s script re-export maps and `rustRevisionContext` are `package` access, and so is the initializer that sets them. A host with its own provider can't supply JavaScript/TypeScript re-exports or Rust crate context, so those calls stay unresolved in GitX. `goPackageImportPath` is public and works well, so the same treatment, perhaps with public builders from a revision's file listing, would close the gap.

## Thread Sanitizer

#83 fixed a build that `-sanitize=thread` rejected: `GitComparisonPlan` sent a mutable `var` array into several `async let` children. The ordinary build accepted it. GitX found the failure only in its own Thread Sanitizer stage. A `swift build -Xswiftc -sanitize=thread` job in FlowDelta's CI would catch the next one before a host does.
