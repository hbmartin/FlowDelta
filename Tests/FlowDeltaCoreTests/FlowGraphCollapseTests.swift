import FlowDeltaCore
import XCTest

/// Folding fully unchanged regions of a function delta into summary nodes.
final class FlowGraphCollapseTests: XCTestCase {
    func testTheOutermostUnchangedRegionCollapsesAndTakesItsNestedRegionsWithIt() {
        let function = CollapseFixture.loopWithIf()

        let collapse = FlowGraphCollapse(function)

        XCTAssertEqual(collapse.collapsedRegionIDs, [CollapseFixture.regionID("h")])
        let summary = try? XCTUnwrap(collapse.collapsedRegions.first)
        XCTAssertEqual(summary?.id, FlowGraphCollapse.summaryID(forRegion: CollapseFixture.regionID("h")))
        XCTAssertEqual(summary?.kind, .loop)
        XCTAssertEqual(summary?.nodeIDs, ["h", "i", "join", "p", "q", "r"].map(CollapseFixture.deltaID).sorted())
        XCTAssertEqual(summary?.nodeCount, 6)
        XCTAssertEqual(summary?.label, "for \u{2026}")
        XCTAssertEqual(summary?.construct, "for loop")
        XCTAssertEqual(summary?.accessibilityLabel, "Collapsed: for loop, 6 unchanged nodes")
        XCTAssertEqual(
            Set(collapse.function.nodes.map(\.id)),
            Set(["entry", "a", "b", "exit"].map(CollapseFixture.deltaID) + [summary?.id].compactMap(\.self))
        )
    }

    func testANestedRegionCollapsesWhenItsParentHoldsAChange() {
        let function = CollapseFixture.loopWithIf(states: ["r": .modified])

        let collapse = FlowGraphCollapse(function)

        XCTAssertEqual(collapse.collapsedRegionIDs, [CollapseFixture.regionID("i")])
        XCTAssertEqual(collapse.collapsedRegions.first?.label, "if \u{2026}")
        XCTAssertEqual(collapse.collapsedRegions.first?.construct, "if statement")
        let ids = Set(collapse.function.nodes.map(\.id))
        XCTAssertTrue(ids.contains(CollapseFixture.deltaID("h")))
        XCTAssertTrue(ids.contains(CollapseFixture.deltaID("r")))
        XCTAssertFalse(ids.contains(CollapseFixture.deltaID("p")))
    }

    func testRegionsWithFewerThanThreeNodesStayOpen() {
        let function = CollapseFixture.loopWithIf(
            states: ["r": .modified],
            regions: [CollapseFixture.region("i", .if, ["i", "p"])]
        )

        XCTAssertEqual(FlowGraphCollapse(function).collapsedRegionIDs, [])
    }

    func testProtectedNodesKeepEveryRegionHoldingThemOpen() {
        let function = CollapseFixture.loopWithIf()

        XCTAssertEqual(FlowGraphCollapse(function, protecting: [CollapseFixture.deltaID("p")]).collapsedRegionIDs, [])
        XCTAssertEqual(
            FlowGraphCollapse(function, protecting: [CollapseFixture.deltaID("r")]).collapsedRegionIDs,
            [CollapseFixture.regionID("i")],
            "A protected node outside the nested region leaves it free to collapse"
        )
    }

    func testRegionsHoldingTheEntryOrTheExitStayOpen() {
        let regions = [
            CollapseFixture.region("entry", .other, ["entry", "a", "h"]),
            CollapseFixture.region("join", .other, ["join", "b", "exit"]),
            CollapseFixture.region("i", .if, ["i", "p", "q"])
        ]
        let function = CollapseFixture.loopWithIf(states: ["r": .modified, "b": .retained], regions: regions)

        XCTAssertEqual(FlowGraphCollapse(function).collapsedRegionIDs, [CollapseFixture.regionID("i")])
    }

    func testANoisyNodeKeepsItsRegionsOpen() {
        let function = CollapseFixture.loopWithIf(noise: ["p": .formatting])

        let collapse = FlowGraphCollapse(function)

        XCTAssertEqual(collapse.collapsedRegionIDs, [], "Hidden noise shows as retained but still changed")
    }

    func testAChangedEdgeInsideARegionKeepsItOpen() {
        let function = CollapseFixture.loopWithIf(edgeStates: ["p>r": .added])

        let collapse = FlowGraphCollapse(function)

        XCTAssertEqual(collapse.collapsedRegionIDs, [CollapseFixture.regionID("i")])
        let summaryID = FlowGraphCollapse.summaryID(forRegion: CollapseFixture.regionID("i"))
        let rerouted = collapse.function.edges.filter { edge in
            edge.new?.source == summaryID || edge.old?.source == summaryID
        }
        XCTAssertEqual(rerouted.count, 1)
        XCTAssertEqual(rerouted.first?.state, .modified, "Merged edges in different states read as modified")
    }

    func testEdgesAreReroutedToTheSummaryWithoutDuplicates() throws {
        let function = CollapseFixture.loopWithIf(states: ["r": .modified], dataEdges: [
            ("a", "p", "total"),
            ("a", "q", "count"),
            ("p", "r", "total"),
            ("q", "r", "total"),
            ("p", "q", "inner")
        ])

        let collapse = FlowGraphCollapse(function)
        let summaryID = FlowGraphCollapse.summaryID(forRegion: CollapseFixture.regionID("i"))
        let edges = CollapseFixture.projectedEdges(of: collapse.function, naming: [summaryID: "S"])

        let touching = edges.filter { $0.source == "S" || $0.target == "S" }
        XCTAssertEqual(touching.map(\.description).sorted(), [
            "S>r:dataDependency:total",
            "S>r:fallthrough",
            "a>S:dataDependency:count, total",
            "h>S:conditionTrue"
        ])
        XCTAssertEqual(Set(edges.map(\.id)).count, edges.count, "Edge IDs stay unique")
        XCTAssertFalse(edges.contains { $0.source == "S" && $0.target == "S" }, "Inner edges disappear")
        XCTAssertFalse(edges.contains { $0.source == "?" || $0.target == "?" }, "Every edge maps to drawn nodes")
        let untouched = try XCTUnwrap(function.edges.first { $0.id == CollapseFixture.edgeID("a", "h", .fallthrough) })
        XCTAssertTrue(collapse.function.edges.contains(untouched), "Edges away from summaries are kept as they are")
        let again = CollapseFixture.projectedEdges(of: FlowGraphCollapse(function).function, naming: [summaryID: "S"])
        XCTAssertEqual(again, edges, "Merged edges keep their IDs across renders")
    }

    func testSummaryIDsDependOnTheRegionOnlyAndOutputIgnoresTheOrderOfRegions() {
        let function = CollapseFixture.loopWithIf()
        // A region as large as the if, overlapping it, so the tie decides which of the two collapses.
        let regions = FlowGraphCollapse.regions(of: function) + [FlowRegion(
            id: CollapseFixture.regionID("z"),
            kind: .other,
            ownerSyntaxID: StableID(rawValue: "syntax.z"),
            entryID: CollapseFixture.deltaID("p"),
            nodeIDs: ["p", "q", "r"].map(CollapseFixture.deltaID),
            parentID: CollapseFixture.regionID("h")
        )]
        let expanded: Set = [CollapseFixture.regionID("h")]

        let first = FlowGraphCollapse(function, expandedRegionIDs: expanded, regions: regions)
        let second = FlowGraphCollapse(function, expandedRegionIDs: expanded, regions: regions.reversed())
        let again = FlowGraphCollapse(function, expandedRegionIDs: expanded, regions: regions)

        XCTAssertEqual(first.collapsedRegionIDs, [CollapseFixture.regionID("i")], "Of equal regions, the first by ID")
        XCTAssertEqual(second.collapsedRegions, first.collapsedRegions)
        XCTAssertEqual(second.function, first.function)
        XCTAssertEqual(again.function, first.function)
        XCTAssertEqual(second.regions.map(\.id), first.regions.map(\.id))
        XCTAssertEqual(
            FlowGraphCollapse.summaryID(forRegion: CollapseFixture.regionID("i")),
            FlowGraphCollapse.summaryID(forRegion: CollapseFixture.regionID("i"))
        )
        XCTAssertNotEqual(
            FlowGraphCollapse.summaryID(forRegion: CollapseFixture.regionID("i")),
            FlowGraphCollapse.summaryID(forRegion: CollapseFixture.regionID("h"))
        )
    }

    func testTheSummaryNodeSpansItsMembersOnEachSide() throws {
        let collapse = FlowGraphCollapse(CollapseFixture.loopWithIf(states: ["r": .modified]))
        let summary = try XCTUnwrap(collapse.function.nodes.first { $0.id == collapse.collapsedRegions.first?.id })

        XCTAssertEqual(summary.state, .retained)
        XCTAssertEqual(summary.new?.id, summary.id)
        XCTAssertEqual(summary.old?.id, summary.id)
        XCTAssertEqual(summary.new?.label, "if \u{2026}")
        XCTAssertEqual(summary.new?.sourceRanges.map(\.start.line), [CollapseFixture.line("i")])
        XCTAssertEqual(summary.new?.sourceRanges.map(\.end.line), [CollapseFixture.line("q")])
        XCTAssertEqual(summary.old?.sourceRanges.map(\.start.line), [CollapseFixture.line("i") + 100])
        XCTAssertEqual(summary.new?.sourceOrder, CollapseFixture.order("i"))
    }

    func testReportsWithoutRecordedRegionsFallBackToHammocks() {
        let function = CollapseFixture.loopWithIf(regions: nil)

        let collapse = FlowGraphCollapse(function)

        let loopRegion = StableID(namespace: "flow-region", components: [CollapseFixture.newID("h").rawValue])
        XCTAssertEqual(collapse.collapsedRegionIDs, [loopRegion])
        XCTAssertTrue(Set(collapse.collapsedRegions.first?.nodeIDs ?? []).isSuperset(of: Set(
            ["h", "i", "p", "q", "r"].map(CollapseFixture.deltaID)
        )))
        XCTAssertEqual(collapse.collapsedRegions.first?.label, "for \u{2026}")
    }

    func testRecordedEmptyRegionsMeanNothingCollapses() {
        XCTAssertEqual(FlowGraphCollapse(CollapseFixture.loopWithIf(regions: [])).collapsedRegionIDs, [])
    }

    func testExpandingARegionOpensItAndCollapsesTheRegionsInside() {
        let collapse = FlowGraphCollapse(CollapseFixture.loopWithIf())

        let expanded = collapse.expanding(regionID: CollapseFixture.regionID("h"))

        XCTAssertEqual(expanded.collapsedRegionIDs, [CollapseFixture.regionID("i")])
        XCTAssertEqual(expanded.expandedRegionIDs, [CollapseFixture.regionID("h")])
        XCTAssertEqual(
            expanded.expanding(regionID: CollapseFixture.regionID("i")).collapsedRegionIDs,
            [],
            "A region the reviewer opened stays open"
        )
        XCTAssertEqual(
            FlowGraphCollapse(
                CollapseFixture.loopWithIf(),
                expandedRegionIDs: [CollapseFixture.regionID("h")]
            ).collapsedRegionIDs,
            [CollapseFixture.regionID("i")]
        )
        let summaryID = FlowGraphCollapse.summaryID(forRegion: CollapseFixture.regionID("h"))
        XCTAssertEqual(collapse.collapsedRegion(withSummaryID: summaryID)?.regionID, CollapseFixture.regionID("h"))
        XCTAssertEqual(
            collapse.collapsedRegion(containing: CollapseFixture.deltaID("p"))?.regionID,
            CollapseFixture.regionID("h")
        )
        XCTAssertNil(collapse.collapsedRegion(containing: CollapseFixture.deltaID("a")))
    }

    func testARegionHoldingAnExpandedOrKeptRegionStaysOpen() {
        let function = CollapseFixture.loopWithIf()

        let collapse = FlowGraphCollapse(function, expandedRegionIDs: [CollapseFixture.regionID("i")])

        XCTAssertEqual(collapse.collapsedRegionIDs, [], "Folding the loop would hide the if the reviewer opened")
        XCTAssertEqual(
            FlowGraphCollapse(
                function,
                expandedRegionIDs: [CollapseFixture.regionID("i"), CollapseFixture.regionID("h")]
            ).collapsedRegionIDs,
            []
        )
        let kept = FlowGraphCollapse(function, keeping: [CollapseFixture.regionID("i")])
        XCTAssertEqual(
            kept.collapsedRegionIDs,
            [CollapseFixture.regionID("i")],
            "A kept region collapses on its own, and the loop around it stays open"
        )
        XCTAssertEqual(kept.keptRegionIDs, [CollapseFixture.regionID("i")])
        XCTAssertEqual(kept.expanding(regionID: CollapseFixture.regionID("i")).collapsedRegionIDs, [])
        XCTAssertEqual(
            FlowGraphCollapse(function, keeping: [CollapseFixture.regionID("h")]).collapsedRegionIDs,
            [CollapseFixture.regionID("h")]
        )
        let unrelated = StableID(rawValue: "region.elsewhere")
        XCTAssertEqual(
            FlowGraphCollapse(function, expandedRegionIDs: [unrelated]).collapsedRegionIDs,
            [CollapseFixture.regionID("h")],
            "An expanded region the function does not have changes nothing"
        )
    }

    func testRegionsAreMappedIntoDeltaNodeIDs() {
        let regions = FlowGraphCollapse.regions(of: CollapseFixture.loopWithIf())

        XCTAssertEqual(regions.map(\.id), [CollapseFixture.regionID("h"), CollapseFixture.regionID("i")].sorted())
        let loop = regions.first { $0.id == CollapseFixture.regionID("h") }
        XCTAssertEqual(loop?.entryID, CollapseFixture.deltaID("h"))
        XCTAssertEqual(loop?.continuationID, CollapseFixture.deltaID("b"))
        XCTAssertEqual(loop?.nodeIDs.contains(CollapseFixture.deltaID("join")), true)
    }

    func testConstructNamesComeFromTheEntryKeywordOrTheRegionKind() {
        XCTAssertEqual(FlowGraphCollapse.construct(kind: .loop, entryLabel: "while x < 3"), "while loop")
        XCTAssertEqual(FlowGraphCollapse.construct(kind: .loop, entryLabel: "total += 1"), "loop")
        XCTAssertEqual(FlowGraphCollapse.construct(kind: .guard, entryLabel: "guard let x"), "guard statement")
        XCTAssertEqual(FlowGraphCollapse.construct(kind: .switch, entryLabel: "switch (mode)"), "switch statement")
        XCTAssertEqual(FlowGraphCollapse.construct(kind: .try, entryLabel: "let x = try f()"), "try block")
        XCTAssertEqual(FlowGraphCollapse.construct(kind: .do, entryLabel: nil), "do block")
        XCTAssertEqual(FlowGraphCollapse.construct(kind: .other, entryLabel: "work()"), "block")
        XCTAssertEqual(FlowGraphCollapse.keyword(kind: .loop, entryLabel: "for(i = 0; i < n; i++)"), "for")
        XCTAssertEqual(FlowGraphCollapse.keyword(kind: .if, entryLabel: "x > 0"), "if")
        XCTAssertEqual(FlowGraphCollapse.keyword(kind: .loop, entryLabel: "repeat"), "repeat")
        XCTAssertEqual(FlowGraphCollapse.construct(kind: .loop, entryLabel: "repeat"), "repeat-while loop")
        XCTAssertEqual(FlowGraphCollapse.keyword(kind: .loop, entryLabel: "do"), "do")
        XCTAssertEqual(FlowGraphCollapse.construct(kind: .loop, entryLabel: "do {"), "do-while loop")
    }

    func testASummaryDecorationReadsAsCollapsed() {
        XCTAssertEqual(
            FlowNodeDecoration(state: .retained, summaryCount: 7, summaryConstruct: "for loop")
                .accessibilityLabel(for: "for \u{2026}"),
            "Collapsed: for loop, 7 unchanged nodes"
        )
        XCTAssertEqual(
            FlowNodeDecoration(state: .retained, summaryCount: 4).accessibilityLabel(for: "loop body"),
            "Collapsed: loop body, 4 unchanged nodes",
            "Without a construct the label names it"
        )
        XCTAssertEqual(
            FlowNodeDecoration(summaryCount: 1, summaryConstruct: "if statement").accessibilityLabel(for: "if"),
            "Collapsed: if statement, 1 unchanged node"
        )
        XCTAssertEqual(
            FlowNodeDecoration(state: .modified, summaryCount: 3, summaryConstruct: "do block")
                .accessibilityLabel(for: "do"),
            "Modified. Collapsed: do block, 3 nodes",
            "A summary of changed nodes keeps its state first"
        )
    }

    func testRegionCommandsLeadTheMenuOnDelta() {
        func context(_ presentation: FlowReviewPresentation, summary: Bool, expanded: Bool) -> FlowNodeMenuContext {
            FlowNodeMenuContext(
                presentation: presentation,
                isCallNode: false,
                hasSourceLocation: true,
                isSliceActive: false,
                isCollapsedSummary: summary,
                canCollapseRegion: expanded
            )
        }
        let rest: [FlowNodeCommand?] = [.showSource, nil, .forwardSlice, .backwardSlice, nil, .copyLabel, .copyLocation]

        XCTAssertEqual(
            FlowNodeMenu.commands(for: context(.delta, summary: true, expanded: false)),
            [.expandRegion, nil] + rest
        )
        XCTAssertEqual(
            FlowNodeMenu.commands(for: context(.delta, summary: false, expanded: true)),
            [.collapseRegion, nil] + rest
        )
        XCTAssertEqual(FlowNodeMenu.commands(for: context(.delta, summary: false, expanded: false)), rest)
        XCTAssertEqual(
            FlowNodeMenu.commands(for: context(.beforeAfter, summary: true, expanded: true)),
            [.showSource, nil, .copyLabel, .copyLocation],
            "Only Delta draws summaries"
        )
        XCTAssertEqual(Array(FlowNodeCommand.allCases.dropFirst(7).prefix(2)), [.expandRegion, .collapseRegion])
    }

    func testCollapsingTwoThousandNodesIsFast() {
        let function = CollapseFixture.manyLoops(count: 250)
        XCTAssertGreaterThanOrEqual(function.nodes.count, 2000)
        _ = FlowGraphCollapse(function)

        var durations: [Duration] = []
        var collapse: FlowGraphCollapse?
        for _ in 0 ..< 5 {
            let clock = ContinuousClock()
            let start = clock.now
            collapse = FlowGraphCollapse(function)
            durations.append(clock.now - start)
        }

        XCTAssertEqual(collapse?.collapsedRegionIDs.count, 249, "Every loop but the changed one collapses")
        let median = durations.sorted()[durations.count / 2]
        #if DEBUG
            XCTAssertLessThan(median, .milliseconds(1000), "Debug bound; release must stay under 50 ms")
        #else
            XCTAssertLessThan(median, .milliseconds(50))
        #endif
    }
}
