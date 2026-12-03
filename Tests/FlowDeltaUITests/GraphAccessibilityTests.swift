import AppKit
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// Assistive apps read the graph top to bottom, grouped by the regions the builders recorded, with elements that keep
/// their identity across queries and frames that follow scrolling and zooming.
@MainActor
final class GraphAccessibilityTests: XCTestCase {
    private typealias Review = GraphAccessibilityReview

    func testNodesReadInLayoutOrderTheSameWayOnEveryRender() throws {
        let view = try Review.shipping(in: self)
        let graph = view.graphView
        let layout = try XCTUnwrap(view.currentLayout)
        let projection = try XCTUnwrap(view.currentProjection)
        XCTAssertTrue(graph.isAccessibilityElement())
        XCTAssertEqual(graph.accessibilityRole(), .group)

        let order = Review.readNodeIDs(of: graph)
        let global = Review.expectedReadingOrder(layout: layout, graph: projection.graph)
        XCTAssertEqual(order.sorted(), view.currentGraphNodeStableIDs.sorted(), "Each node reads once")
        // A child reads where its first node does, and a group's nodes read in reading order.
        let position = Dictionary(uniqueKeysWithValues: global.enumerated().map { ($1, $0) })
        let children = Review.children(of: graph)
        let childNodes = children.map { child -> [Int] in
            let nodes = (child as? FlowNodeView).map { [$0] }
                ?? ((child as? NSAccessibilityElement)?.accessibilityChildren() ?? [])
                .compactMap { $0 as? FlowNodeView }
            return nodes.compactMap { position[$0.stableID.rawValue] }
        }
        XCTAssertTrue(childNodes.allSatisfy { $0 == $0.sorted() && !$0.isEmpty })
        let firsts = childNodes.compactMap(\.first)
        XCTAssertEqual(firsts, firsts.sorted())
        XCTAssertEqual(firsts.first, 0)

        XCTAssertTrue(zip(children, Review.children(of: graph)).allSatisfy { $0 === $1 }, "Same elements per query")
        view.setPresentation(.beforeAfter)
        view.setPresentation(.delta)
        XCTAssertEqual(Review.readNodeIDs(of: graph), order)
        let groupIDs = Review.groups(of: graph).map { $0.accessibilityIdentifier() }
        XCTAssertEqual(Review.groups(of: view.graphView).map { $0.accessibilityIdentifier() }, groupIDs)
        XCTAssertTrue(
            zip(Review.groups(of: graph), children.compactMap { $0 as? NSAccessibilityElement })
                .allSatisfy { $0 === $1 },
            "A region keeps its element across renders"
        )

        let other = try Review.shipping(in: self)
        XCTAssertEqual(Review.readNodeIDs(of: other.graphView), order, "Another review of the report reads the same")
    }

    func testEachTopLevelRegionIsAGroupNamingItsConstructAndChanges() throws {
        let view = try Review.shipping(in: self)
        let graph = view.graphView
        let function = try XCTUnwrap(view.currentFunction)
        let regions = FlowGraphCollapse.regions(of: function)
        let topLevel = regions.filter { $0.parentID == nil }
        XCTAssertGreaterThanOrEqual(topLevel.count, 2, "\(regions.map(\.kind))")

        let groups = Review.groups(of: graph)
        XCTAssertEqual(
            Set(groups.map { $0.accessibilityIdentifier() }),
            Set(topLevel.map { Review.identifier(ofRegion: $0.id) })
        )
        let states = Dictionary(uniqueKeysWithValues: function.nodes.map { ($0.id, $0.state) })
        for region in topLevel {
            let group = try XCTUnwrap(groups
                .first { $0.accessibilityIdentifier() == Review.identifier(ofRegion: region.id) })
            XCTAssertEqual(group.accessibilityRole(), .group)
            XCTAssertTrue(group.accessibilityParent() as AnyObject? === graph)
            let members = (group.accessibilityChildren() ?? []).compactMap { $0 as? FlowNodeView }
            XCTAssertEqual(Set(members.map(\.stableID)), Set(region.nodeIDs))
            XCTAssertTrue(members.allSatisfy { $0.accessibilityParent() as AnyObject? === group })
            let changed = region.nodeIDs.count { [.added, .removed, .modified].contains(states[$0]) }
            let affected = region.nodeIDs.count { states[$0] == .affected }
            let entry = function.nodes.first { $0.id == region.entryID }.flatMap { $0.new ?? $0.old }?.label
            let construct = FlowGraphCollapse.construct(kind: region.kind, entryLabel: entry)
            XCTAssertEqual(group.accessibilityLabel(), FlowGraphRegionGroup.label(
                construct: construct,
                nodeCount: region.nodeIDs.count,
                changedCount: changed,
                affectedCount: affected
            ))
        }
        let loop = try XCTUnwrap(topLevel.first { $0.kind == .loop })
        let loopGroup = try XCTUnwrap(groups
            .first { $0.accessibilityIdentifier() == Review.identifier(ofRegion: loop.id) })
        XCTAssertTrue(
            loopGroup.accessibilityLabel()?.hasPrefix("for loop, \(loop.nodeIDs.count) nodes, 1 changed") == true,
            loopGroup.accessibilityLabel() ?? ""
        )

        let grouped = Set(topLevel.flatMap(\.nodeIDs).map(\.rawValue))
        let loose = Review.children(of: graph).compactMap { ($0 as? FlowNodeView)?.stableID.rawValue }
        XCTAssertEqual(Set(loose), Set(view.currentGraphNodeStableIDs).subtracting(grouped))
        XCTAssertTrue(loose
            .allSatisfy { graph.nodeView(withStableID: $0)?.accessibilityParent() as AnyObject? === graph })
    }

    func testBeforeAfterGroupsEachSideByItsOwnRegions() throws {
        let view = try Review.shipping(in: self)
        view.setPresentation(.beforeAfter)
        let function = try XCTUnwrap(view.currentFunction)
        for (graph, side) in [(view.graphView, function.oldGraph), (view.comparisonGraphView, function.newGraph)] {
            let side = try XCTUnwrap(side)
            let topLevel = (side.regions ?? FlowGraphAnalysis(side).regions).filter { $0.parentID == nil }
            XCTAssertFalse(topLevel.isEmpty)
            XCTAssertEqual(
                Set(Review.groups(of: graph).map { $0.accessibilityIdentifier() }),
                Set(topLevel.map { Review.identifier(ofRegion: $0.id) })
            )
            XCTAssertEqual(Review.readNodeIDs(of: graph).sorted(), graph.renderedStableIDs)
        }
    }

    func testGroupLabelsCountNodesInWords() {
        XCTAssertEqual(
            FlowGraphRegionGroup.label(construct: "for loop", nodeCount: 6, changedCount: 2, affectedCount: 0),
            "for loop, 6 nodes, 2 changed"
        )
        XCTAssertEqual(
            FlowGraphRegionGroup.label(construct: "if statement", nodeCount: 1, changedCount: 0, affectedCount: 1),
            "if statement, 1 node, 1 affected"
        )
        XCTAssertEqual(
            FlowGraphRegionGroup.label(construct: "do block", nodeCount: 3, changedCount: 1, affectedCount: 2),
            "do block, 3 nodes, 1 changed, 2 affected"
        )
        XCTAssertEqual(
            FlowGraphRegionGroup.label(construct: "while loop", nodeCount: 4, changedCount: 0, affectedCount: 0),
            "while loop, 4 nodes, unchanged"
        )
    }

    func testACollapsedSummaryIsALeafInsideTheRegionThatHoldsIt() throws {
        let view = try Review.nestedLoop()
        let function = try XCTUnwrap(view.currentFunction)
        let regions = FlowGraphCollapse.regions(of: function)
        let outer = try XCTUnwrap(regions.first { $0.kind == .if && $0.parentID == nil })
        let loop = try XCTUnwrap(regions.first { $0.kind == .loop })
        let before = Review.groups(of: view.graphView).map { $0.accessibilityIdentifier() }
        XCTAssertEqual(before, [Review.identifier(ofRegion: outer.id)])

        view.setCollapsesUnchanged(true)
        let summaryID = try XCTUnwrap(view.overlays.regionCollapse.summaries.values.first { $0.regionID == loop.id }).id
        let groups = Review.groups(of: view.graphView)
        XCTAssertEqual(groups.map { $0.accessibilityIdentifier() }, [Review.identifier(ofRegion: outer.id)])
        let group = try XCTUnwrap(groups.first)
        let members = (group.accessibilityChildren() ?? []).compactMap { $0 as? FlowNodeView }
        let summary = try XCTUnwrap(members.first { $0.stableID == summaryID }, "The summary reads inside its region")
        XCTAssertEqual(summary.accessibilityLabel(), "Collapsed: for loop, \(loop.nodeIDs.count) unchanged nodes")
        XCTAssertEqual(summary.accessibilityCustomActions()?.map(\.name), ["Expand for loop"])
        XCTAssertNil(summary.accessibilityChildren()?.first { $0 is FlowNodeView }, "A summary is a leaf")
        XCTAssertTrue(group.accessibilityLabel()?.hasPrefix("if statement, \(outer.nodeIDs.count) nodes") == true)
        XCTAssertTrue(members.allSatisfy { !loop.nodeIDs.contains($0.stableID) }, "Folded nodes are not read")
        XCTAssertEqual(members.count, outer.nodeIDs.count - loop.nodeIDs.count + 1)

        view.setCollapsesUnchanged(false)
        XCTAssertTrue(Review.groups(of: view.graphView).first === group, "The region keeps its element")
        XCTAssertEqual(group.accessibilityChildren()?.count, outer.nodeIDs.count)
    }

    func testAGroupAskedDirectlyAfterARedrawReadsTheNodesNowDrawn() throws {
        let view = try Review.nestedLoop()
        let regions = try FlowGraphCollapse.regions(of: XCTUnwrap(view.currentFunction))
        let outer = try XCTUnwrap(regions.first { $0.kind == .if && $0.parentID == nil })
        let loop = try XCTUnwrap(regions.first { $0.kind == .loop })
        let group = try XCTUnwrap(Review.groups(of: view.graphView).first)
        let expanded = (group.accessibilityChildren() ?? []).compactMap { $0 as? FlowNodeView }
        XCTAssertEqual(expanded.count, outer.nodeIDs.count)
        let children = Review.children(of: view.graphView)
        let navigation = (view.graphView.accessibilityChildrenInNavigationOrder() ?? []).compactMap { $0 as? NSObject }
        XCTAssertEqual(navigation.count, children.count, "Groups are navigated too")
        XCTAssertTrue(zip(navigation, children).allSatisfy { $0 === $1 })

        // VoiceOver may hold the group and ask it again without first asking the graph for its children.
        view.setCollapsesUnchanged(true)
        let collapsed = (group.accessibilityChildren() ?? []).compactMap { $0 as? FlowNodeView }
        XCTAssertEqual(collapsed.count, outer.nodeIDs.count - loop.nodeIDs.count + 1)
        XCTAssertTrue(collapsed.allSatisfy { $0.superview === view.graphView }, "Each member is drawn")
        XCTAssertTrue(collapsed.allSatisfy { !loop.nodeIDs.contains($0.stableID) }, "Folded nodes are not read")
        XCTAssertEqual(
            group.accessibilityFrame(),
            try NSAccessibility.screenRect(
                fromView: view.graphView,
                rect: collapsed.dropFirst().reduce(XCTUnwrap(collapsed.first).frame) { $0.union($1.frame) }
            )
        )
        XCTAssertEqual(group.accessibilityChildrenInNavigationOrder()?.count, collapsed.count)

        // A group the graph no longer reads holds nothing.
        try view.display(makeShippingReport())
        XCTAssertEqual(group.accessibilityChildren()?.count, 0)
    }

    func testRegionFramesFollowScrollingAndZooming() throws {
        let frame = CGRect(x: 0, y: 0, width: 1280, height: 820)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let view = try Review.shipping(in: self)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let graph = view.graphView
        let group = try XCTUnwrap(Review.groups(of: graph).first)

        func expectedFrame() -> CGRect {
            let members = (group.accessibilityChildren() ?? []).compactMap { $0 as? FlowNodeView }
            let union = members.dropFirst().reduce(members.first?.frame ?? .zero) { $0.union($1.frame) }
            return NSAccessibility.screenRect(fromView: graph, rect: union)
        }
        let initial = group.accessibilityFrame()
        XCTAssertFalse(initial.isEmpty)
        XCTAssertEqual(initial, expectedFrame())

        view.zoomToActualSize()
        view.zoomIn()
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(group.accessibilityFrame(), expectedFrame())
        XCTAssertGreaterThan(group.accessibilityFrame().width, initial.width, "Zooming in widens the group")

        let zoomed = group.accessibilityFrame()
        view.graphScrollView.contentView.scroll(to: CGPoint(x: 40, y: 60))
        view.graphScrollView.reflectScrolledClipView(view.graphScrollView.contentView)
        XCTAssertEqual(group.accessibilityFrame(), expectedFrame())
        XCTAssertNotEqual(group.accessibilityFrame().origin, zoomed.origin, "Scrolling moves the group")
    }
}
