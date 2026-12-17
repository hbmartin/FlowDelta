/// How a plan's changed files, and with hunk alignment their hunks, divide between its slices.
///
/// A file belongs to every slice with a changed entity on either of its sides. A hunk belongs to the slices of the
/// innermost changed entities it touches: its target lines are read against the entities' target ranges, and its base
/// lines against their base ranges, so a deletion is read against the base. A hunk that touches no changed entity
/// belongs to every slice that changes the file. A file without a unified diff that parses is one hunk.
struct StackAlignment {
    /// Files with one slice, by slice index.
    private(set) var sliceFiles: [[FlowStackFile]]
    /// Hunks with one slice, by slice index.
    private(set) var sliceHunks: [[FlowStackHunk]]
    private(set) var sharedFiles: [FlowStackFile] = []
    private(set) var sharedHunks: [FlowStackHunk] = []
    private(set) var diagnostics: [FlowStackDiagnostic] = []

    init(files: [StackFile], graph: StackGraph, index: StackEntityIndex, alignment: FlowStackAlignment) {
        sliceFiles = Array(repeating: [], count: graph.slices.count)
        sliceHunks = Array(repeating: [], count: graph.slices.count)
        for file in files {
            var owners = Set(file.entityIDs.compactMap { graph.sliceOfEntity[$0] })
            if let slice = graph.sliceOfFile[ExactPath(file.path)] {
                owners.insert(slice)
            }
            guard !owners.isEmpty else { continue }
            let landing = owners.sorted { graph.landing[$0] < graph.landing[$1] }
            let stackFile = FlowStackFile(
                oldPath: file.comparison.old?.path,
                newPath: file.comparison.new?.path,
                sliceIDs: landing.map { graph.slices[$0].id }
            )
            if landing.count == 1 {
                sliceFiles[landing[0]].append(stackFile)
            } else {
                sharedFiles.append(stackFile)
            }
            if alignment == .hunks || (alignment == .mixed && landing.count > 1) {
                align(file, owners: owners, graph: graph, index: index)
            }
        }
    }

    private mutating func align(_ file: StackFile, owners: Set<Int>, graph: StackGraph, index: StackEntityIndex) {
        let candidates = StackLineCandidates(file: file, graph: graph, index: index)
        let comparison = file.comparison
        let hunks = readHunks(of: file).map { hunks in
            hunks.map { hunk in
                let touched = candidates.owners(of: hunk)
                return (hunk.oldLines, hunk.newLines, touched.isEmpty ? owners : touched)
            }
        } ?? [(Self.wholeFile(comparison.old?.text), Self.wholeFile(comparison.new?.text), owners)]
        for (oldLines, newLines, slices) in hunks {
            let landing = slices.sorted { graph.landing[$0] < graph.landing[$1] }
            let hunk = FlowStackHunk(
                path: file.path,
                oldLines: oldLines,
                newLines: newLines,
                sliceIDs: landing.map { graph.slices[$0].id }
            )
            if landing.count == 1 {
                sliceHunks[landing[0]].append(hunk)
            } else {
                sharedHunks.append(hunk)
            }
        }
    }

    /// The file's hunks, from the patches of its diff that name it, or nil when the whole file is one hunk.
    private mutating func readHunks(of file: StackFile) -> [UnifiedDiffHunk]? {
        guard let diff = file.comparison.unifiedDiff else {
            diagnostics.append(FlowStackDiagnostic(
                code: .missingUnifiedDiff,
                path: file.path,
                message: "`\(file.path)` has no unified diff, so its whole change is one hunk."
            ))
            return nil
        }
        do {
            let hunks = try UnifiedFilePatch.hunks(
                in: UnifiedDiffParser().parse(diff),
                oldPath: file.comparison.old?.path,
                newPath: file.comparison.new?.path
            )
            return hunks.isEmpty ? nil : hunks
        } catch {
            diagnostics.append(FlowStackDiagnostic(
                code: .malformedUnifiedDiff,
                path: file.path,
                message: "The unified diff of `\(file.path)` does not parse, so its whole change is one hunk."
            ))
            return nil
        }
    }

    /// A one-based span over every line of `text`.
    private static func wholeFile(_ text: String?) -> DiffLineSpan {
        guard let text, !text.isEmpty else { return DiffLineSpan(start: 0, count: 0) }
        let newline = UInt8(ascii: "\n")
        let breaks = text.utf8.count { $0 == newline }
        return DiffLineSpan(start: 1, count: text.utf8.last == newline ? breaks : breaks + 1)
    }
}

/// The zero-based line ranges of a file's changed entities on each side, with their slices.
private struct StackLineCandidates {
    struct Candidate {
        let lines: ClosedRange<Int>
        let slice: Int
    }

    private var old: [Candidate] = []
    private var new: [Candidate] = []

    init(file: StackFile, graph: StackGraph, index: StackEntityIndex) {
        for id in file.entityIDs {
            guard let change = index.entries[id]?.change, let slice = graph.sliceOfEntity[id] else { continue }
            if let entity = change.old, Self.isEntity(entity, in: file.comparison.old) {
                old.append(Candidate(lines: entity.range.stackLines, slice: slice))
            }
            if let entity = change.new, Self.isEntity(entity, in: file.comparison.new) {
                new.append(Candidate(lines: entity.range.stackLines, slice: slice))
            }
        }
    }

    /// Whether the entity is in the snapshot's file: whether its path has the snapshot's path's bytes, as git tells
    /// files apart.
    private static func isEntity(_ entity: SourceEntity, in snapshot: SourceSnapshot?) -> Bool {
        snapshot.map { ExactPath.isSame(entity.path, as: $0.path) } ?? false
    }

    func owners(of hunk: UnifiedDiffHunk) -> Set<Int> {
        Self.owners(of: Self.lines(hunk.oldLines), among: old).union(Self.owners(
            of: Self.lines(hunk.newLines),
            among: new
        ))
    }

    /// The zero-based lines of a one-based span, or nil when it is empty.
    private static func lines(_ span: DiffLineSpan) -> ClosedRange<Int>? {
        guard span.count >= 1, span.start >= 1 else { return nil }
        return span.start - 1 ... span.start + span.count - 2
    }

    /// The slices of the candidates that own some of the lines: lines inside a candidate nested in another belong to
    /// the nested one.
    private static func owners(of span: ClosedRange<Int>?, among candidates: [Candidate]) -> Set<Int> {
        guard let span else { return [] }
        let touching = candidates.filter { $0.lines.overlaps(span) }
        var owners: Set<Int> = []
        for candidate in touching where !owners.contains(candidate.slice) {
            let part = candidate.lines.clamped(to: span)
            let nested = touching.filter {
                $0.lines != candidate.lines && candidate.lines.contains($0.lines.lowerBound)
                    && candidate.lines.contains($0.lines.upperBound) && $0.lines.overlaps(part)
            }.map { $0.lines.clamped(to: part) }
            if !covers(nested, part) {
                owners.insert(candidate.slice)
            }
        }
        return owners
    }

    private static func covers(_ ranges: [ClosedRange<Int>], _ part: ClosedRange<Int>) -> Bool {
        var next = part.lowerBound
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if range.lowerBound > next {
                return false
            }
            next = max(next, range.upperBound + 1)
            if next > part.upperBound {
                return true
            }
        }
        return next > part.upperBound
    }
}

extension SourceRange {
    /// The zero-based lines the range covers. A range that ends at the start of a line does not cover that line.
    var stackLines: ClosedRange<Int> {
        let last = end.line > start.line && end.utf16Column == 0 ? end.line - 1 : end.line
        return start.line ... max(start.line, last)
    }
}
