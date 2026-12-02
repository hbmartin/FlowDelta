/// Places added code in the base text by the kept statements around it in the branch's text, rather than by the
/// graph: code added at the end of a loop body runs into the loop header, and code added at the end of a then-block
/// runs into the statement after the `if`, though neither stands there in the text.
struct ConflictInsertionPlaces {
    /// A statement the branch keeps, with a range on both sides.
    private struct Kept {
        let id: StableID
        let new: SourceRange
        let base: SourceRange

        func contains(_ range: SourceRange) -> Bool {
            new.start < range.start && range.end <= new.end
        }
    }

    /// Sorted by their start on the branch, then ID.
    private let kept: [Kept]
    /// The function's last base line, or nil for a function the base lacks.
    private let functionEnd: Int?

    init(_ function: FunctionFlowDelta) {
        functionEnd = function.entityChange.old?.range.end.line
        kept = function.nodes.compactMap { node -> Kept? in
            guard let old = node.old, let new = node.new, !old.isStructural, !new.isStructural,
                  let newRange = ConflictFunctionChanges.span(new.sourceRanges),
                  let baseRange = ConflictFunctionChanges.span(old.sourceRanges)
            else { return nil }
            return Kept(id: new.id, new: newRange, base: baseRange)
        }.sorted { ($0.new.start, $0.id) < ($1.new.start, $1.id) }
    }

    /// The base lines that code added at `range` on the branch touches.
    ///
    /// The code's block is the innermost kept statement whose text holds it, such as a loop or an `if`, or else the
    /// whole function. Within the block, the code follows the kept statement that ends last before it, and touches
    /// two base lines: that statement's last line and the line after it, both moved down by the lines the branch
    /// has between the statement and the code, such as blank lines. They never pass the next kept statement's first
    /// line or the block's last line, the enclosing statement's or else the function's, so the code stays in its
    /// block. With no kept statement before it in the block, the code touches the line before the next kept
    /// statement and that statement's first line, and with neither, the block's last two lines. Nil when the
    /// function keeps no statement with a range.
    func lines(at range: SourceRange) -> ClosedRange<Int>? {
        let enclosing = kept.filter { $0.contains(range) }.max { first, second in
            (first.new.start, second.new.end, first.id) < (second.new.start, first.new.end, second.id)
        }
        let block = kept.filter { candidate in
            guard !candidate.contains(range) else { return false }
            guard let enclosing else { return true }
            return enclosing.new.start <= candidate.new.start && candidate.new.end <= enclosing.new.end
        }
        let previous = block.filter { $0.new.end <= range.start }.max { ($0.new.end, $0.id) < ($1.new.end, $1.id) }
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
}
