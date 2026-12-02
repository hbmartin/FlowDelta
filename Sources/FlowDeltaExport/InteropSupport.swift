import FlowDeltaCore

/// The revision a node or entity is read from.
enum RevisionSide: String {
    case base
    case target
}

extension FlowNodeDelta {
    /// The node as the target has it, or as the base had it when the target has none, with that side.
    var located: (side: RevisionSide, node: FlowNode)? {
        if let new {
            return (.target, new)
        }
        return old.map { (.base, $0) }
    }

    /// Whether the node itself was added, removed or modified.
    var isChanged: Bool {
        state == .added || state == .removed || state == .modified
    }
}

extension FunctionFlowDelta {
    /// The function's declaration on `side`.
    func entity(on side: RevisionSide) -> SourceEntity? {
        side == .target ? entityChange.new : entityChange.old
    }

    /// Whether an export lists the function as changed when `noise` shows the report: it was added, moved or
    /// renamed, or it was modified and the policy does not hide all of its change (the gate's `modified` rule).
    func isListedAsChanged(noise: FlowNoisePolicy) -> Bool {
        switch entityChange.kind {
        case .added, .moved, .renamed: true
        case .modified: !noise.hides(FlowNoiseFilter.noiseLevel(of: self))
        case .removed, .unchanged: false
        }
    }
}

extension SourceRange {
    /// The 1-based lines the range touches, first to last. A range that ends at the start of a later line does not
    /// touch that line.
    var lines: ClosedRange<Int> {
        let first = start.line + 1
        let last = end.utf16Column == 0 && end.line > start.line ? end.line : end.line + 1
        return first ... max(first, last)
    }
}

extension Sequence<SourceRange> {
    /// The range that starts first, ties broken by the earlier end.
    var earliest: SourceRange? {
        self.min { ($0.start.utf16Offset, $0.end.utf16Offset) < ($1.start.utf16Offset, $1.end.utf16Offset) }
    }
}
