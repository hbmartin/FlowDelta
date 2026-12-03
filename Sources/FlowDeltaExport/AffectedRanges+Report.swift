import FlowDeltaCore

public extension AffectedRanges {
    /// The `scope` lines of `report` once `noise` hides the changes it hides (`FlowNoiseFilter`), as
    /// ``AffectedRanges`` describes.
    ///
    /// `additionalChangedPaths` names files the revision changed that FlowDelta did not analyze, such as files in a
    /// language it does not parse, by their target paths relative to the same root as the report's. Each is listed
    /// whole unless the report lists its path, so a caller may pass every path the revision added, modified or
    /// renamed to; deleted files are best left out.
    init(
        report: RevisionFlowDeltaReport,
        scope: AffectedRangeScope,
        noise: FlowNoisePolicy = .showAll,
        additionalChangedPaths: [String] = []
    ) {
        var linesByPath = Self.lines(of: report, scope: scope, noise: noise)
        var unfiltered: [String: [ClosedRange<Int>]]?
        for file in report.files where file.isChanged {
            guard let path = file.comparison.new?.path, linesByPath[path, default: []].isEmpty else { continue }
            if noise != .showAll {
                let lines = unfiltered ?? Self.lines(of: report, scope: scope, noise: .showAll)
                unfiltered = lines
                // The policy hides every change FlowDelta found in the file.
                if !lines[path, default: []].isEmpty {
                    continue
                }
            }
            linesByPath[path] = [0 ... 0]
        }
        let listed = Set(report.files.compactMap { $0.comparison.new?.path })
        for path in additionalChangedPaths where !listed.contains(path) {
            linesByPath[path] = [0 ... 0]
        }
        self.init(base: report.base.value, target: report.target.value, scope: scope, linesByPath: linesByPath)
    }
}

private extension AffectedRanges {
    /// The lines each file's changes name, by target path, before whole-file ranges.
    static func lines(
        of report: RevisionFlowDeltaReport,
        scope: AffectedRangeScope,
        noise: FlowNoisePolicy
    ) -> [String: [ClosedRange<Int>]] {
        var linesByPath: [String: [ClosedRange<Int>]] = [:]
        for file in report.files {
            let target = file.comparison.new
            let hunkLines = file.comparison.unifiedDiff.map(UnifiedDiffLines.target(of:)) ?? []
            for function in file.functionDeltas {
                guard let entity = function.entityChange.new else { continue }
                let header = scope == .functions ? [] : changedHeader(
                    of: function.entityChange,
                    targetText: target?.path == entity.path ? target?.text : nil,
                    hunkLines: target?.path == entity.path ? hunkLines : []
                )
                linesByPath[entity.path, default: []]
                    .append(contentsOf: lines(of: function, declaredBy: entity, scope: scope, noise: noise))
                linesByPath[entity.path, default: []].append(contentsOf: header)
            }
            let flowEntityIDs = Set(file.functionDeltas.compactMap { $0.entityChange.new?.id })
            let declarations = DeclarationLines(file.entityChanges.compactMap(\.new))
            for change in file.entityChanges where change.kind.listsTargetLines {
                guard let entity = change.new, !flowEntityIDs.contains(entity.id) else { continue }
                linesByPath[entity.path, default: []].append(contentsOf: declarations.ownLines(of: entity))
            }
            if let path = target?.path, !hunkLines.isEmpty {
                linesByPath[path, default: []]
                    .append(contentsOf: declarations.uncovered(hunkLines, in: path))
            }
        }
        return linesByPath
    }

    static func changedHeader(
        of change: EntityChange,
        targetText: String?,
        hunkLines: [ClosedRange<Int>]
    ) -> [ClosedRange<Int>] {
        guard let target = change.new else { return [] }
        let zeroBased = target.declarationHeaderLines(in: targetText)
        let header = (zeroBased.lowerBound + 1) ... (zeroBased.upperBound + 1)
        let changed = hunkLines.filter { $0.overlaps(header) }.map { $0.clamped(to: header) }
        guard let base = change.old else { return changed.isEmpty ? [header] : changed }
        if base.name != target.name || !base.hasSameDeclarationHeader(as: target) {
            return changed.isEmpty ? [header] : changed
        }
        return base.declarationHeader == nil || target.declarationHeader == nil ? changed : []
    }

    /// The `scope` lines of a function, or its whole declaration when the report lists it as changed but `scope`
    /// names none of its lines.
    static func lines(
        of function: FunctionFlowDelta,
        declaredBy entity: SourceEntity,
        scope: AffectedRangeScope,
        noise: FlowNoisePolicy
    ) -> [ClosedRange<Int>] {
        let isListed = function.isListedAsChanged(noise: noise)
        guard scope != .functions else { return isListed ? [entity.range.lines] : [] }
        let states: Set<DeltaState> = scope == .impact ? [.added, .modified, .affected] : [.added, .modified]
        let lines = FlowNoiseFilter.apply(noise, to: function).function.nodes
            .filter { states.contains($0.state) }
            .flatMap { $0.new?.sourceRanges.map(\.lines) ?? [] }
        return lines.isEmpty && isListed ? [entity.range.lines] : lines
    }
}

private extension FileFlowDelta {
    /// Whether the file's text or any of its declarations changed.
    var isChanged: Bool {
        comparison.old?.text != comparison.new?.text || entityChanges.contains { $0.kind != .unchanged }
    }
}

private extension EntityChangeKind {
    /// Whether the change has target lines to list: the declaration was added, modified, moved or renamed.
    var listsTargetLines: Bool {
        switch self {
        case .added, .modified, .moved, .renamed: true
        case .removed, .unchanged: false
        }
    }
}

/// One file's target declarations, for the lines a declaration covers itself and the lines none covers.
private struct DeclarationLines {
    /// The declarations in start order.
    private let entities: [SourceEntity]

    init(_ entities: [SourceEntity]) {
        self.entities = entities.sorted { $0.range.start.utf16Offset < $1.range.start.utf16Offset }
    }

    /// The lines of `entity` that no declaration nested in it covers, and always its first line, which holds its
    /// header.
    func ownLines(of entity: SourceEntity) -> [ClosedRange<Int>] {
        let range = entity.range
        let nested = entities[firstIndex(startingAtOrAfter: range.start.utf16Offset)...]
            .prefix { $0.range.start.utf16Offset < range.end.utf16Offset }
            .filter { $0.path == entity.path && $0.range != range && $0.range.end <= range.end }
            .map(\.range.lines)
        let lines = range.lines
        return Self.subtracting(nested, from: [lines]) + [lines.lowerBound ... lines.lowerBound]
    }

    /// The parts of `lines` that no declaration in `path` covers.
    func uncovered(_ lines: [ClosedRange<Int>], in path: String) -> [ClosedRange<Int>] {
        Self.subtracting(entities.filter { $0.path == path }.map(\.range.lines), from: AffectedRanges.merged(lines))
    }

    private func firstIndex(startingAtOrAfter offset: Int) -> Int {
        var low = 0
        var high = entities.count
        while low < high {
            let middle = (low + high) / 2
            if entities[middle].range.start.utf16Offset < offset {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }

    /// `ranges` less every line of `covered`.
    private static func subtracting(
        _ covered: [ClosedRange<Int>],
        from ranges: [ClosedRange<Int>]
    ) -> [ClosedRange<Int>] {
        let covered = AffectedRanges.merged(covered)
        return ranges.flatMap { range in
            var parts: [ClosedRange<Int>] = []
            var next = range.lowerBound
            for hole in covered where hole.upperBound >= next && hole.lowerBound <= range.upperBound {
                if hole.lowerBound > next {
                    parts.append(next ... hole.lowerBound - 1)
                }
                next = hole.upperBound + 1
            }
            if next <= range.upperBound {
                parts.append(next ... range.upperBound)
            }
            return parts
        }
    }
}

/// The target lines a unified diff adds or changes, and for a deletion with nothing added in its place the target
/// line before it. Text outside hunks, such as file headers, is skipped.
private enum UnifiedDiffLines {
    static func target(of diff: String) -> [ClosedRange<Int>] {
        var lines: [ClosedRange<Int>] = []
        var hunk: Hunk?
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            guard var current = hunk else {
                hunk = Hunk(header: line)
                continue
            }
            current.read(line, into: &lines)
            hunk = current.isFinished ? nil : current
        }
        return lines
    }

    /// A hunk being read, from its header `@@ -oldStart[,oldCount] +newStart[,newCount] @@`, where a count defaults
    /// to 1.
    private struct Hunk {
        /// The target line the next added or context line is on.
        private var nextLine: Int
        private var remainingOld: Int
        private var remainingNew: Int
        /// Whether lines were removed since the last added or context line.
        private var isDeleting = false

        init?(header: Substring) {
            guard header.hasPrefix("@@ -") else { return nil }
            let fields = header.dropFirst(3).split(separator: " ", maxSplits: 2)
            guard fields.count >= 2, fields[1].hasPrefix("+"),
                  let old = Self.span(fields[0].dropFirst()),
                  let new = Self.span(fields[1].dropFirst())
            else { return nil }
            // A hunk that adds nothing names the target line before it.
            nextLine = new.length == 0 ? new.start + 1 : new.start
            remainingOld = old.length
            remainingNew = new.length
        }

        var isFinished: Bool {
            remainingOld <= 0 && remainingNew <= 0
        }

        mutating func read(_ line: Substring, into lines: inout [ClosedRange<Int>]) {
            switch line.first {
            case "+":
                lines.append(nextLine ... nextLine)
                nextLine += 1
                remainingNew -= 1
                isDeleting = false
            case "-":
                remainingOld -= 1
                isDeleting = true
            case "\\":
                return
            default:
                endDeletion(into: &lines)
                nextLine += 1
                remainingOld -= 1
                remainingNew -= 1
            }
            if isFinished {
                endDeletion(into: &lines)
            }
        }

        private mutating func endDeletion(into lines: inout [ClosedRange<Int>]) {
            guard isDeleting else { return }
            let line = max(nextLine - 1, 1)
            lines.append(line ... line)
            isDeleting = false
        }

        private static func span(_ text: Substring) -> (start: Int, length: Int)? {
            let parts = text.split(separator: ",", omittingEmptySubsequences: false)
            guard let start = Int(parts[0]), start >= 0, parts.count <= 2 else { return nil }
            guard parts.count == 2 else { return (start, 1) }
            return Int(parts[1]).flatMap { $0 >= 0 ? (start, $0) : nil }
        }
    }
}
