import Foundation

/// The cues that tell a node's delta state apart without color, so a review reads the same in grayscale and to a
/// reviewer who cannot tell its hues apart. A renderer draws each cue it finds here; overlays change only the
/// decoration the cue is made from.
///
/// | Decoration | Cue |
/// |---|---|
/// | added | a "+" badge |
/// | removed | a dashed outline and a "−" badge |
/// | modified | a half fill: one half of the node in a stronger tint |
/// | affected | an outer ring |
/// | retained | none |
/// | low-confidence pairing, in any state | a dotted outline, unless the node is removed or structural |
/// | uncovered (or partly covered) added, modified or affected node | an "untested" (or "partly tested") badge |
/// | summary of collapsed nodes, in any state | a stack of cards and an "N nodes" caption |
///
/// A retained node has no state cue of its own, but it is dotted when it was paired with low confidence and stacked
/// when it summarizes collapsed nodes. A node of a plain graph has no decoration and so no cue.
public struct FlowStateCue: Hashable, Sendable {
    /// How the node's outline is stroked.
    public enum Outline: String, CaseIterable, Hashable, Sendable {
        case solid
        /// A removed node.
        case dashed
        /// A node paired with low confidence.
        case dotted
    }

    /// A small labeled mark on the node's edge.
    public enum Badge: String, CaseIterable, Hashable, Sendable {
        /// An added node.
        case added
        /// A removed node.
        case removed
        /// A changed node none of whose instrumented lines ran.
        case untested
        /// A changed node whose code ran only in part.
        case partlyTested

        /// The badge's text.
        public var text: String {
            switch self {
            case .added: "+"
            case .removed: "\u{2212}"
            case .untested: "untested"
            case .partlyTested: "partly tested"
            }
        }

        /// What the badge is called when the cues are spoken.
        public var spokenName: String {
            switch self {
            case .added: "plus badge"
            case .removed: "minus badge"
            case .untested: "untested badge"
            case .partlyTested: "partly tested badge"
            }
        }
    }

    /// A pairing scored below this, by anything but identity, is low-confidence. Node pairings by GumTree mapping
    /// score the Dice similarity the matcher accepted them at (it accepts from 0.5). A pairing by a unique label scores
    /// 0.8, and pairings by equal IDs or names (`exactName`) are never low. Structural nodes are never low either:
    /// they pair by their role and owner, so the 0.5 a join gets when its owner paired only through its header is no
    /// doubt about the pairing.
    public static let lowConfidenceScore = 0.8

    public var outline: Outline
    /// Whether one half of the node is filled in a stronger tint (modified).
    public var isHalfFilled: Bool
    /// Whether an outer ring surrounds the node (affected).
    public var hasRing: Bool
    /// The badges, in drawing order.
    public var badges: [Badge]
    /// Whether the node's pairing is low-confidence, even when the outline shows something else.
    public var isLowConfidence: Bool
    /// How many nodes a summary node stands for.
    public var summaryCount: Int?

    public init(
        outline: Outline = .solid,
        isHalfFilled: Bool = false,
        hasRing: Bool = false,
        badges: [Badge] = [],
        isLowConfidence: Bool = false,
        summaryCount: Int? = nil
    ) {
        self.outline = outline
        self.isHalfFilled = isHalfFilled
        self.hasRing = hasRing
        self.badges = badges
        self.isLowConfidence = isLowConfidence
        self.summaryCount = summaryCount
    }

    /// The cues for a decoration of `node`. A structural node (``FlowNode/isStructural``) is never low-confidence.
    public init(_ decoration: FlowNodeDecoration, node: FlowNode? = nil) {
        let state = decoration.state
        let isLowConfidence = node?.isStructural != true && (decoration.confidence.map(Self.isLowConfidence) ?? false)
        var badges: [Badge] = []
        switch state {
        case .added: badges.append(.added)
        case .removed: badges.append(.removed)
        default: break
        }
        if let state, Self.isChanged(state) {
            switch decoration.coverage {
            case .uncovered: badges.append(.untested)
            case .partiallyCovered: badges.append(.partlyTested)
            default: break
            }
        }
        self.init(
            outline: state == .removed ? .dashed : (isLowConfidence ? .dotted : .solid),
            isHalfFilled: state == .modified,
            hasRing: state == .affected,
            badges: badges,
            isLowConfidence: isLowConfidence,
            summaryCount: decoration.summaryCount
        )
    }

    /// Whether a pairing is low-confidence: scored below ``lowConfidenceScore`` by anything but identity.
    public static func isLowConfidence(_ confidence: MatchConfidence) -> Bool {
        confidence.tier != .exactName && confidence.score < lowConfidenceScore
    }

    /// Whether coverage counts for a node in `state`: added, modified and affected nodes, as in
    /// `FlowCoverageReport`.
    static func isChanged(_ state: DeltaState) -> Bool {
        state == .added || state == .modified || state == .affected
    }

    /// The caption of a summary node, such as "5 nodes".
    public var summaryText: String? {
        summaryCount.map { $0 == 1 ? "1 node" : "\($0) nodes" }
    }

    /// Each cue in words, in drawing order: outline, fill, ring, badges, confidence, summary.
    public var descriptions: [String] {
        var result: [String] = []
        if outline == .dashed {
            result.append("dashed outline")
        }
        if isHalfFilled {
            result.append("half fill")
        }
        if hasRing {
            result.append("outer ring")
        }
        result += badges.map(\.spokenName)
        if isLowConfidence {
            result.append("low-confidence pairing")
        }
        if let summaryCount {
            result.append("stack of \(summaryCount) \(summaryCount == 1 ? "node" : "nodes")")
        }
        return result
    }
}

public extension FlowNodeDecoration {
    /// The cues of `node` with this decoration.
    func cue(for node: FlowNode? = nil) -> FlowStateCue {
        FlowStateCue(self, node: node)
    }

    /// A node's accessibility label: its state first, then its label lines, such as "Added. guard !items.isEmpty".
    /// A node without a state reads as its label. A summary reads as what it collapses, named by its construct or
    /// else its label, such as "Collapsed: for loop, 7 unchanged nodes"; one in a changed state says so first.
    func accessibilityLabel(for label: String) -> String {
        let text = label.split(separator: "\n", omittingEmptySubsequences: true).joined(separator: ", ")
        if let summaryCount {
            let isUnchanged = state == nil || state == .retained
            let nodes = "\(summaryCount) \(isUnchanged ? "unchanged " : "")\(summaryCount == 1 ? "node" : "nodes")"
            let summary = "Collapsed: \(summaryConstruct ?? text), \(nodes)"
            guard let changedState = state, !isUnchanged else { return summary }
            return "\(Self.spokenName(of: changedState)). \(summary)"
        }
        guard let nodeState = state else { return text }
        return "\(Self.spokenName(of: nodeState)). \(text)"
    }

    /// The accessibility help of `node` with this decoration: its state, its cues and how it was paired. A structural
    /// node reads as paired by its role and owner, without the score.
    func accessibilityHelp(for node: FlowNode? = nil) -> String {
        guard let state else { return "Control-flow node" }
        var sentences = ["Flow node state: \(Self.spokenName(of: state).lowercased())."]
        let cues = cue(for: node).descriptions
        if !cues.isEmpty {
            sentences.append("Cues: \(cues.joined(separator: ", ")).")
        }
        if confidence != nil, node?.isStructural == true {
            sentences.append("Paired by its role and owner.")
        } else if let confidence {
            let score = String(format: "%.2f", confidence.score)
            sentences.append("Paired by \(Self.spokenName(of: confidence.tier)), score \(score).")
        }
        return sentences.joined(separator: " ")
    }

    /// The word a review uses for a state: retained nodes read as unchanged.
    static func spokenName(of state: DeltaState) -> String {
        switch state {
        case .added: "Added"
        case .removed: "Removed"
        case .modified: "Modified"
        case .affected: "Affected"
        case .retained: "Unchanged"
        }
    }

    private static func spokenName(of tier: MatchTier) -> String {
        switch tier {
        case .exactName: "identity"
        case .signature: "signature"
        case .structuralHash: "identical structure"
        case .fuzzyTokens: "token similarity"
        case .gumTree: "syntax mapping"
        }
    }
}
