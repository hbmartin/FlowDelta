/// Places added code in the base text by the kept statements around it in the branch's text, rather than by the
/// graph: code added at the end of a loop body runs into the loop header, and code added at the end of a then-block
/// runs into the statement after the `if`, though neither stands there in the text.
struct ConflictInsertionPlaces {
    /// Text the branch keeps: a statement, or a whole compound statement, with its range on both sides.
    private struct Kept {
        let new: SourceRange
        let base: SourceRange

        func contains(_ range: SourceRange) -> Bool {
            new.start < range.start && range.end <= new.end
        }

        /// Orders by start on the branch, then base start; nested text by its end, outermost first.
        static func precedes(_ first: Kept, _ second: Kept) -> Bool {
            (first.new.start, second.new.end, first.base.start, second.base.end)
                < (second.new.start, first.new.end, second.base.start, first.base.end)
        }
    }

    /// The kept statements with a range on both sides, in `Kept.precedes` order.
    private let statements: [Kept]
    /// The kept compound statements, from the end of their header to their closing line.
    private let blocks: [Kept]
    /// The function's last base line, or nil for a function the base lacks.
    private let functionEnd: Int?

    init(_ function: FunctionFlowDelta, baseIDByNewID: [StableID: StableID]) {
        functionEnd = function.entityChange.old?.range.end.line
        statements = function.nodes.compactMap { node -> Kept? in
            guard let old = node.old, let new = node.new, !old.isStructural, !new.isStructural,
                  let newRange = ConflictFunctionChanges.span(new.sourceRanges),
                  let baseRange = ConflictFunctionChanges.span(old.sourceRanges)
            else { return nil }
            return Kept(new: newRange, base: baseRange)
        }.sorted(by: Kept.precedes)
        blocks = Self.blocks(function, baseIDByNewID: baseIDByNewID).sorted(by: Kept.precedes)
    }

    /// The base lines that code added at `range` on the branch touches.
    ///
    /// The code's block is the innermost kept compound statement whose text holds it, such as a loop or an `if`, or
    /// else the whole function. Within the block, the code follows the kept statement that ends last before it, and
    /// touches two base lines: that statement's last line and the line after it, both moved down by the lines the
    /// branch has between the statement and the code, such as blank lines. They never pass the next kept
    /// statement's first line or the block's last line, the compound statement's or else the function's, so the
    /// code stays in its block. With no kept statement before it in the block, the code touches the line before the
    /// next kept statement and that statement's first line, and with neither, the block's last two lines. Nil when
    /// the function keeps no statement with a range.
    func lines(at range: SourceRange) -> ClosedRange<Int>? {
        let enclosing = (blocks + statements).filter { $0.contains(range) }.max(by: Kept.precedes)
        let block = statements.filter { candidate in
            guard !candidate.contains(range) else { return false }
            guard let enclosing else { return true }
            return enclosing.new.start <= candidate.new.start && candidate.new.end <= enclosing.new.end
        }
        let previous = block.filter { $0.new.end <= range.start }.max { first, second in
            (first.new.end, first.new.start) < (second.new.end, second.new.start)
        }
        let next = block.first { $0.new.start >= range.start }
        if let previous {
            let end = previous.base.end.line
            let gap = range.start.line - previous.new.end.line - 1
            let lower = gap < 0 ? end : end + gap
            let upper = gap < 0 ? end : end + gap + 1
            let limits = [next?.base.start.line, enclosing?.base.end.line ?? functionEnd]
            guard let limit = limits.compactMap(\.self).min(), upper > limit else { return lower ... upper }
            return min(lower, max(end, limit - 1), limit) ... limit
        }
        if let next {
            let line = next.base.start.line
            return max(0, line - 1) ... line
        }
        guard let enclosing else { return nil }
        let end = enclosing.base.end.line
        return max(enclosing.base.start.line, end - 1) ... end
    }

    // MARK: Compound statements

    /// The compound statements both sides have, with their whole text: each region the branch's graph records,
    /// paired with the base region it corresponds to, and each region's owner looked up in the entity's syntax.
    /// A decision node covers only its header, so only the syntax says where the statement's body ends. Empty for
    /// graphs that record no regions, as before 0.4.
    private static func blocks(_ function: FunctionFlowDelta, baseIDByNewID: [StableID: StableID]) -> [Kept] {
        guard let newRegions = function.newGraph?.regions, let baseRegions = function.oldGraph?.regions,
              !newRegions.isEmpty, !baseRegions.isEmpty,
              let newBody = function.entityChange.new?.body, let baseBody = function.entityChange.old?.body
        else { return [] }
        var baseByEntry: [StableID: FlowRegion] = [:]
        for region in baseRegions where baseByEntry[region.entryID] == nil {
            baseByEntry[region.entryID] = region
        }
        let owners = newRegions.compactMap { region -> (new: StableID, base: StableID)? in
            guard let base = baseRegion(of: region, in: baseRegions, byEntry: baseByEntry, baseIDByNewID: baseIDByNewID)
            else { return nil }
            return (region.ownerSyntaxID, base.ownerSyntaxID)
        }
        let newRanges = syntaxRanges(in: newBody, of: Set(owners.map(\.new)))
        let baseRanges = syntaxRanges(in: baseBody, of: Set(owners.map(\.base)))
        return owners.compactMap { owner in
            guard let new = newRanges[owner.new], let base = baseRanges[owner.base] else { return nil }
            return Kept(new: new, base: base)
        }
    }

    /// The base region of the same kind that `region` keeps: the one its entry's counterpart enters, or else the
    /// smallest that holds the counterparts of all its kept nodes, as when the branch adds a `do` block's first
    /// statement. Nil for a region the branch adds.
    private static func baseRegion(
        of region: FlowRegion,
        in baseRegions: [FlowRegion],
        byEntry: [StableID: FlowRegion],
        baseIDByNewID: [StableID: StableID]
    ) -> FlowRegion? {
        if let entry = baseIDByNewID[region.entryID], let base = byEntry[entry], base.kind == region.kind {
            return base
        }
        let kept = Set(region.nodeIDs.compactMap { baseIDByNewID[$0] })
        guard !kept.isEmpty else { return nil }
        return baseRegions.filter { $0.kind == region.kind && kept.isSubset(of: $0.nodeIDs) }
            .min { ($0.nodeIDs.count, $0.id) < ($1.nodeIDs.count, $1.id) }
    }

    /// The ranges of the syntax nodes `ids` names under `root`.
    private static func syntaxRanges(in root: SyntaxNode, of ids: Set<StableID>) -> [StableID: SourceRange] {
        var ranges: [StableID: SourceRange] = [:]
        var stack = [root]
        while let node = stack.popLast(), ranges.count < ids.count {
            if ids.contains(node.id) {
                ranges[node.id] = node.range
            }
            stack.append(contentsOf: node.children)
        }
        return ranges
    }
}
