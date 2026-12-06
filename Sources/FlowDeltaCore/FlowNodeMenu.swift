/// A command in a graph node's context menu.
public enum FlowNodeCommand: String, CaseIterable, Sendable {
    /// Calls mode: switch to the delta of the function this call node stands for.
    case reviewFunction
    case showSource
    case forwardSlice
    case backwardSlice
    case clearSlice
    case copyLabel
    case copyLocation
    /// Added in 0.4: unfold the collapsed region a summary node stands for.
    case expandRegion
    /// Added in 0.4: fold again the expanded region the node sits in.
    case collapseRegion
    /// Added in 0.4: explain why the node is in the delta, in place.
    case explain
}

/// What the context menu of one graph node depends on.
public struct FlowNodeMenuContext: Hashable, Sendable {
    public var presentation: FlowReviewPresentation
    /// The node is a call-graph node rather than a control-flow node.
    public var isCallNode: Bool
    public var hasSourceLocation: Bool
    public var isSliceActive: Bool
    /// A call node whose function has a delta in this report.
    public var hasReviewableFunction: Bool
    /// The node is a summary standing for a collapsed region. Added in 0.4.
    public var isCollapsedSummary: Bool
    /// The node sits in a region the reviewer expanded, which can collapse again. Added in 0.4.
    public var canCollapseRegion: Bool
    /// The review can explain the node: a control-flow node of the displayed function delta. Added in 0.4.
    public var canExplain: Bool

    public init(
        presentation: FlowReviewPresentation,
        isCallNode: Bool,
        hasSourceLocation: Bool,
        isSliceActive: Bool,
        hasReviewableFunction: Bool = false,
        isCollapsedSummary: Bool = false,
        canCollapseRegion: Bool = false,
        canExplain: Bool = false
    ) {
        self.presentation = presentation
        self.isCallNode = isCallNode
        self.hasSourceLocation = hasSourceLocation
        self.isSliceActive = isSliceActive
        self.hasReviewableFunction = hasReviewableFunction
        self.isCollapsedSummary = isCollapsedSummary
        self.canCollapseRegion = canCollapseRegion
        self.canExplain = canExplain
    }
}

/// Decides which commands a graph node's context menu offers, in order.
public enum FlowNodeMenu {
    /// The commands in menu order; `nil` marks a separator between groups. Empty groups are left out.
    public static func commands(for context: FlowNodeMenuContext) -> [FlowNodeCommand?] {
        var groups: [[FlowNodeCommand]] = []
        if context.isCallNode {
            groups.append((context.hasReviewableFunction ? [.reviewFunction] : [])
                + (context.hasSourceLocation ? [.showSource] : []))
        } else {
            // Only Delta draws collapsed regions.
            if context.presentation == .delta {
                groups.append((context.isCollapsedSummary ? [.expandRegion] : [])
                    + (context.canCollapseRegion ? [.collapseRegion] : []))
            }
            groups.append((context.hasSourceLocation ? [.showSource] : []) + (context.canExplain ? [.explain] : []))
            // Slices follow control and data causality, which only the delta presentation draws.
            if context.presentation == .delta {
                groups.append([.forwardSlice, .backwardSlice] + (context.isSliceActive ? [.clearSlice] : []))
            }
        }
        groups.append([.copyLabel] + (context.hasSourceLocation ? [.copyLocation] : []))
        return groups.filter { !$0.isEmpty }.enumerated().flatMap { index, group in
            (index == 0 ? [] : [nil]) + group.map(Optional.some)
        }
    }

    /// "path:line", one-based, as Copy Location puts it on the pasteboard.
    public static func location(path: String, range: SourceRange) -> String {
        "\(path):\(range.start.line + 1)"
    }
}

public extension CallGraphNode {
    /// The stable ID of the call-graph node for an entity change, shared by the analyzer and the review view.
    static func stableID(for change: EntityChange) -> StableID {
        var components = [
            change.old?.path ?? "",
            change.new?.path ?? "",
            change.old?.qualifiedName ?? "",
            change.new?.qualifiedName ?? ""
        ]
        if change.old?.scriptLocalMethod == true || change.new?.scriptLocalMethod == true {
            components.append(change.old.map { String($0.range.start.utf16Offset) } ?? "")
            components.append(change.new.map { String($0.range.start.utf16Offset) } ?? "")
        }
        return StableID(namespace: "call-node", components: components)
    }
}
