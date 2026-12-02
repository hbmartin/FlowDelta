import FlowDeltaCore
import Foundation
#if canImport(OSLog)
    import OSLog
#endif

public struct GumTreeConfiguration: Sendable, Hashable {
    /// The smallest height of an isomorphic subtree that anchors the top-down phase.
    public var minimumAnchorHeight: Int
    /// The least similarity for a bottom-up container or a token-aligned sibling pair.
    public var minimumDiceSimilarity: Double

    public init(minimumAnchorHeight: Int = 2, minimumDiceSimilarity: Double = 0.50) {
        self.minimumAnchorHeight = minimumAnchorHeight
        self.minimumDiceSimilarity = minimumDiceSimilarity
    }
}

/// Maps the nodes of two syntax trees with GumTree (Falleri et al., ASE 2014) and the simple recovery of
/// Falleri and Martinez (ICSE 2024), extended with an order-preserving token alignment for siblings of a
/// repeated kind.
///
/// 1. **Top-down:** isomorphic subtrees of at least `minimumAnchorHeight` map from the tallest down.
///    Ambiguous copies are resolved by the similarity of their parents, then by position, then by ID.
/// 2. **Bottom-up:** in post-order, an unmapped container maps to the most similar unmapped ancestor of
///    its descendants' images when their Dice similarity reaches `minimumDiceSimilarity`.
/// 3. **Recovery:** after each bottom-up pair and the roots, unmapped children pair by isomorphism, then
///    shape, then a kind unique on both sides, then token similarity in sibling order.
///
/// Each mapping's score is 1 for an identical anchor, the Dice similarity for a bottom-up container, and
/// the similarity that paired it for a recovered node. Every tie is broken by position and then by
/// `StableID`, so the result never depends on hashing or dictionary order.
public struct GumTreeMatcher: Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "GumTree")
    public let configuration: GumTreeConfiguration

    public init(configuration: GumTreeConfiguration = .init()) {
        self.configuration = configuration
    }

    public func match(old oldRoot: SyntaxNode, new newRoot: SyntaxNode) -> EditScript {
        var interner = GumTreeInterner()
        let oldIndex = GumTreeTreeIndex(root: oldRoot, interner: &interner)
        let newIndex = GumTreeTreeIndex(root: newRoot, interner: &interner)
        var matching = GumTreeMatching(old: oldIndex, new: newIndex, configuration: configuration)
        matching.matchTopDown()
        matching.matchBottomUp()
        let result = matching.editScript()
        for duplicate in result.duplicateIDs {
            Self.logger.error("Duplicate syntax ID mapped once: \(duplicate.rawValue, privacy: .public)")
        }
        Self.logger.debug(
            "GumTree produced \(result.script.mappings.count) mappings and \(result.script.operations.count) operations"
        )
        return result.script
    }
}
