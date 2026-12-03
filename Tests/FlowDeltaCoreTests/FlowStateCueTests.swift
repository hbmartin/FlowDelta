import FlowDeltaCore
import XCTest

/// Every delta state has a cue besides its color, so a review reads the same in grayscale and to a reviewer who
/// cannot tell its hues apart.
final class FlowStateCueTests: XCTestCase {
    func testEachChangedStateHasItsOwnCue() {
        let added = FlowStateCue(FlowNodeDecoration(state: .added))
        XCTAssertEqual(added.badges, [.added])
        XCTAssertEqual(added.outline, .solid)
        XCTAssertFalse(added.isHalfFilled)
        XCTAssertFalse(added.hasRing)

        let removed = FlowStateCue(FlowNodeDecoration(state: .removed))
        XCTAssertEqual(removed.badges, [.removed])
        XCTAssertEqual(removed.outline, .dashed)

        let modified = FlowStateCue(FlowNodeDecoration(state: .modified, confidence: exact))
        XCTAssertTrue(modified.isHalfFilled)
        XCTAssertEqual(modified.badges, [])
        XCTAssertEqual(modified.outline, .solid)

        let affected = FlowStateCue(FlowNodeDecoration(state: .affected, confidence: exact))
        XCTAssertTrue(affected.hasRing)
        XCTAssertFalse(affected.isHalfFilled)
        XCTAssertEqual(affected.badges, [])

        let cues = [added, removed, modified, affected]
        XCTAssertEqual(Set(cues).count, cues.count, "No two changed states share a cue")
    }

    func testRetainedAndPlainNodesHaveNoCue() {
        XCTAssertEqual(FlowStateCue(FlowNodeDecoration(state: .retained, confidence: exact)), FlowStateCue())
        XCTAssertEqual(FlowStateCue(FlowNodeDecoration()), FlowStateCue())
        XCTAssertEqual(FlowStateCue().descriptions, [])
    }

    func testLowConfidencePairingIsDottedBelowTheThresholdUnlessPairedByIdentity() {
        XCTAssertEqual(FlowStateCue.lowConfidenceScore, 0.8)
        let weak = MatchConfidence(tier: .gumTree, score: 0.62)
        let strong = MatchConfidence(tier: .gumTree, score: 0.8)
        let identity = MatchConfidence(tier: .exactName, score: 0.5)

        XCTAssertTrue(FlowStateCue.isLowConfidence(weak))
        XCTAssertFalse(FlowStateCue.isLowConfidence(strong), "The threshold itself is confident")
        XCTAssertFalse(FlowStateCue.isLowConfidence(identity), "Equal IDs or names are never a guess")
        XCTAssertTrue(FlowStateCue.isLowConfidence(MatchConfidence(tier: .fuzzyTokens, score: 0.79)))

        let retained = FlowStateCue(FlowNodeDecoration(state: .retained, confidence: weak))
        XCTAssertEqual(retained.outline, .dotted)
        XCTAssertTrue(retained.isLowConfidence)
        let modified = FlowStateCue(FlowNodeDecoration(state: .modified, confidence: weak))
        XCTAssertEqual(modified.outline, .dotted)
        XCTAssertTrue(modified.isHalfFilled, "Low confidence adds to the state's cue")

        let removed = FlowStateCue(FlowNodeDecoration(state: .removed, confidence: weak))
        XCTAssertEqual(removed.outline, .dashed, "The removed outline wins over the dotted one")
        XCTAssertTrue(removed.isLowConfidence)
    }

    /// Structural nodes are paired by their role and owner, not by similarity, so their score is no doubt.
    func testAStructuralNodesScoreIsNoPairingDoubt() {
        let mapped = MatchConfidence(tier: .gumTree, score: 0.5)
        let statement = FlowNode(id: StableID(rawValue: "work"), kind: .basicBlock, label: "total += 1", sourceOrder: 2)
        let join = FlowNode(
            id: StableID(rawValue: "join"),
            kind: .basicBlock,
            label: "after for",
            sourceOrder: 3,
            synthesis: FlowNodeSynthesis(role: FlowNodeSynthesis.loopExit, ownerSyntaxID: StableID(rawValue: "loop"))
        )
        let entry = FlowNode(id: StableID(rawValue: "entry"), kind: .entry, label: "Entry", sourceOrder: 0)

        for state in [DeltaState.retained, .modified, .affected] {
            let decoration = FlowNodeDecoration(state: state, confidence: mapped)
            XCTAssertTrue(decoration.cue(for: statement).isLowConfidence, "\(state)")
            XCTAssertEqual(decoration.cue(for: statement).outline, .dotted, "\(state)")
            for node in [join, entry] {
                let cue = decoration.cue(for: node)
                XCTAssertFalse(cue.isLowConfidence, "\(node.label) \(state)")
                XCTAssertEqual(cue.outline, .solid, "\(node.label) \(state)")
                XCTAssertEqual(cue, FlowStateCue(decoration, node: node))
            }
        }
        XCTAssertEqual(
            FlowNodeDecoration(state: .modified, confidence: mapped).accessibilityHelp(for: join),
            "Flow node state: modified. Cues: half fill. Paired by its role and owner."
        )
        XCTAssertEqual(
            FlowNodeDecoration(state: .modified, confidence: mapped).accessibilityHelp(for: statement),
            "Flow node state: modified. Cues: half fill, low-confidence pairing. Paired by syntax mapping, score 0.50."
        )
    }

    func testUncoveredChangedNodesAreBadgedUntested() {
        let untested = FlowStateCue(FlowNodeDecoration(state: .added, coverage: .uncovered))
        XCTAssertEqual(untested.badges, [.added, .untested])
        let partly = FlowStateCue(FlowNodeDecoration(state: .affected, coverage: .partiallyCovered))
        XCTAssertEqual(partly.badges, [.partlyTested])
        XCTAssertEqual(
            FlowStateCue(FlowNodeDecoration(state: .modified, coverage: .uncovered)).badges,
            [.untested]
        )
        for state in [DeltaState.retained, .removed] {
            XCTAssertFalse(
                FlowStateCue(FlowNodeDecoration(state: state, coverage: .uncovered)).badges.contains(.untested),
                "Only a changed node's coverage is a cue: \(state)"
            )
        }
        for coverage in [CoverageStatus.covered, .unknown, .notApplicable] {
            XCTAssertEqual(FlowStateCue(FlowNodeDecoration(state: .modified, coverage: coverage)).badges, [])
        }
    }

    func testSummaryNodesShowHowManyNodesTheyStandFor() {
        let summary = FlowStateCue(FlowNodeDecoration(state: .retained, summaryCount: 5))
        XCTAssertEqual(summary.summaryCount, 5)
        XCTAssertEqual(summary.summaryText, "5 nodes")
        XCTAssertEqual(FlowStateCue(FlowNodeDecoration(summaryCount: 1)).summaryText, "1 node")
        XCTAssertNil(FlowStateCue(FlowNodeDecoration(state: .retained)).summaryText)
    }

    func testBadgesHaveShortGlyphs() {
        XCTAssertEqual(FlowStateCue.Badge.added.text, "+")
        XCTAssertEqual(FlowStateCue.Badge.removed.text, "\u{2212}")
        XCTAssertEqual(FlowStateCue.Badge.untested.text, "untested")
        XCTAssertEqual(FlowStateCue.Badge.partlyTested.text, "partly tested")
    }

    func testCueDescriptionsNameEveryCueInDrawingOrder() {
        let decoration = FlowNodeDecoration(
            state: .removed,
            confidence: MatchConfidence(tier: .gumTree, score: 0.5),
            summaryCount: 3
        )
        XCTAssertEqual(FlowStateCue(decoration).descriptions, [
            "dashed outline",
            "minus badge",
            "low-confidence pairing",
            "stack of 3 nodes"
        ])
        XCTAssertEqual(FlowStateCue(FlowNodeDecoration(state: .modified)).descriptions, ["half fill"])
        XCTAssertEqual(FlowStateCue(FlowNodeDecoration(state: .affected)).descriptions, ["outer ring"])
        XCTAssertEqual(
            FlowStateCue(FlowNodeDecoration(state: .added, coverage: .uncovered)).descriptions,
            ["plus badge", "untested badge"]
        )
    }

    func testAccessibilityLabelLeadsWithTheState() {
        XCTAssertEqual(
            FlowNodeDecoration(state: .added).accessibilityLabel(for: "guard !items.isEmpty"),
            "Added. guard !items.isEmpty"
        )
        XCTAssertEqual(
            FlowNodeDecoration(state: .affected).accessibilityLabel(for: "var total = 0\nvia control"),
            "Affected. var total = 0, via control"
        )
        XCTAssertEqual(FlowNodeDecoration(state: .retained).accessibilityLabel(for: "Entry"), "Unchanged. Entry")
        XCTAssertEqual(FlowNodeDecoration().accessibilityLabel(for: "a\nb"), "a, b")
        XCTAssertEqual(
            FlowNodeDecoration(state: .retained, summaryCount: 4).accessibilityLabel(for: "loop body"),
            "Collapsed: loop body, 4 unchanged nodes"
        )
    }

    func testAccessibilityHelpCarriesTheCuesAndTheConfidence() {
        XCTAssertEqual(
            FlowNodeDecoration(state: .modified, confidence: MatchConfidence(tier: .gumTree, score: 0.61))
                .accessibilityHelp(),
            "Flow node state: modified. Cues: half fill, low-confidence pairing. "
                + "Paired by syntax mapping, score 0.61."
        )
        XCTAssertEqual(
            FlowNodeDecoration(state: .added).accessibilityHelp(),
            "Flow node state: added. Cues: plus badge."
        )
        XCTAssertEqual(
            FlowNodeDecoration(state: .retained, confidence: exact).accessibilityHelp(),
            "Flow node state: unchanged. Paired by identity, score 1.00."
        )
        XCTAssertEqual(FlowNodeDecoration().accessibilityHelp(), "Control-flow node")
    }

    private var exact: MatchConfidence {
        MatchConfidence(tier: .exactName, score: 1)
    }
}
