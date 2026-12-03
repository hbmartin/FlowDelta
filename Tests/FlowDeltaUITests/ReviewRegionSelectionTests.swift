import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// What Collapse Unchanged does to the selection: a summary or a node the review must show is never hidden, a hidden
/// node expands its region when chosen, and the review state names nodes it can restore.
@MainActor
final class ReviewRegionSelectionTests: XCTestCase {
    private typealias Review = RegionCollapseReview

    func testExpandingANestedSummaryKeepsTheRegionAroundItOpen() throws {
        let view = try Review.makeView()
        let header = try Review.loopHeaderID(in: view)
        let branchEntry = try Review.region(.if, in: view).entryID.rawValue
        view.selectGraphNode(withStableID: header)
        view.setCollapsesUnchanged(true)
        let inner = try Review.summaryID(in: view)
        view.selectGraphNode(withStableID: inner)
        view.redrawDeltaOverlays()
        XCTAssertEqual(Review.summaryIDs(in: view), [inner], "The loop never swallows the selected summary")
        XCTAssertEqual(view.selectedGraphNodeStableID, inner)

        view.graphView.keyDown(with: Self.keyEvent("\r", code: 36))

        XCTAssertEqual(Review.summaryIDs(in: view), [], "The loop around the expanded if stays open")
        XCTAssertTrue(view.currentGraphNodeStableIDs.contains(header))
        XCTAssertEqual(view.selectedGraphNodeStableID, branchEntry)

        XCTAssertTrue(view.collapseExpandedRegion(containing: branchEntry))
        XCTAssertEqual(Review.summaryIDs(in: view), [inner], "Collapsing the if folds it alone")
        XCTAssertTrue(view.currentGraphNodeStableIDs.contains(header))
        XCTAssertEqual(view.selectedGraphNodeStableID, inner)
    }

    func testCollapsingARegionClosesTheExpandedRegionsInsideIt() throws {
        let view = try Review.makeView()
        let header = try Review.loopHeaderID(in: view)
        view.setCollapsesUnchanged(true)
        try view.expandSummary(withStableID: Review.summaryID(in: view))
        try view.expandSummary(withStableID: Review.summaryID(in: view))
        XCTAssertEqual(Review.summaryIDs(in: view), [])
        view.selectGraphNode(withStableID: header)

        XCTAssertTrue(view.collapseExpandedRegion(containing: header))

        let loop = try Review.region(.loop, in: view)
        XCTAssertEqual(Review.summaryIDs(in: view), [FlowGraphCollapse.summaryID(forRegion: loop.id).rawValue])
        try view.expandSummary(withStableID: Review.summaryID(in: view))
        XCTAssertEqual(Review.summaryIDs(in: view).count, 1, "The if inside folds again once the loop reopens")
    }

    func testSelectingAHiddenNodeExpandsItsRegion() throws {
        let view = try Review.makeView()
        view.setCollapsesUnchanged(true)
        let summary = try Review.summaryID(in: view)
        let branch = try Review.nodeID(labeled: "item.price + item.tax", in: view)
        XCTAssertFalse(view.currentGraphNodeStableIDs.contains(branch.rawValue))

        view.selectGraphNode(withStableID: branch.rawValue)

        XCTAssertEqual(view.selectedGraphNodeStableID, branch.rawValue)
        XCTAssertFalse(view.currentGraphNodeStableIDs.contains(summary))
        XCTAssertEqual(view.state.selectedNodeStableID, branch.rawValue)

        view.graphView.selectNode(withStableID: nil)
        view.setCollapsesUnchanged(false)
        view.setCollapsesUnchanged(true)
        let target = try XCTUnwrap(view.currentFunction?.nodes.first { $0.id == branch }?.new?.id)
        view.selectGraphNode(withStableID: target.rawValue)
        XCTAssertEqual(view.selectedGraphNodeStableID, branch.rawValue, "A target node ID finds its delta node")
    }

    func testTheStateNamesTheEntryOfASelectedSummary() throws {
        let view = try Review.makeView()
        let header = try Review.loopHeaderID(in: view)
        view.setCollapsesUnchanged(true)
        let summary = try Review.summaryID(in: view)

        view.selectGraphNode(withStableID: summary)

        XCTAssertEqual(view.selectedGraphNodeStableID, summary)
        XCTAssertEqual(view.state.selectedNodeStableID, header, "A summary ID would not restore once it is gone")

        let restored = try Review.makeView()
        restored.setCollapsesUnchanged(true)
        try restored.selectGraphNode(withStableID: XCTUnwrap(view.state.selectedNodeStableID))
        XCTAssertEqual(restored.selectedGraphNodeStableID, header, "The state restores by expanding the region")
    }

    func testASelectedSummaryGivesWayToItsEntry() throws {
        let view = try Review.makeView()
        let header = try Review.loopHeaderID(in: view)
        view.setCollapsesUnchanged(true)
        try view.selectGraphNode(withStableID: Review.summaryID(in: view))

        view.setCollapsesUnchanged(false)

        XCTAssertEqual(view.selectedGraphNodeStableID, header, "Turning collapse off selects the region's entry")
    }

    func testAPausedSliceKeepsItsOriginOnScreenThroughAWalkthrough() throws {
        let view = try Review.makeView()
        let branch = try Review.nodeID(labeled: "item.price + item.tax", in: view).rawValue
        view.selectGraphNode(withStableID: branch)
        view.setSlice(.forward)
        view.beginWalkthrough()
        XCTAssertNotNil(view.walkthroughIndex)
        XCTAssertNotEqual(view.selectedGraphNodeStableID, branch)

        view.setCollapsesUnchanged(true)
        XCTAssertTrue(view.graphView.containsNode(withStableID: branch), "The paused slice's origin stays drawn")

        view.endWalkthrough()
        XCTAssertEqual(view.selectedGraphNodeStableID, branch)
        XCTAssertEqual(view.sliceDirection, .forward)
    }
}
