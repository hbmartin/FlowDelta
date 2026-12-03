import AppKit
import FlowDeltaAnalysis
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// The graph's custom rotors walk the added, removed, modified, affected and untested nodes in reading order, both
/// ways, ending at the last and first result. A search changes nothing; VoiceOver focusing a result selects it as a
/// click would.
@MainActor
final class GraphRotorTests: XCTestCase {
    private typealias Review = GraphAccessibilityReview

    func testEachStateRotorWalksItsNodesInReadingOrderBothWaysAndStopsAtTheEnds() throws {
        let view = try Review.shipping(in: self)
        let graph = view.graphView
        XCTAssertEqual(graph.accessibilityCustomRotors().map(\.label), ["Added", "Removed", "Modified", "Affected"])
        let order = graph.accessibilityNodeOrder
        let states = view.displayedNodeStates
        var found = 0
        for (label, state) in [
            ("Added", DeltaState.added),
            ("Removed", .removed),
            ("Modified", .modified),
            ("Affected", .affected)
        ] {
            let rotor = try namedRotor(label, of: graph)
            let expected = order.map(\.rawValue).filter { states[$0] == state }
            found += expected.count
            XCTAssertEqual(walk(rotor, .next, steps: expected.count), expected, label)
            XCTAssertEqual(walk(rotor, .previous, steps: expected.count), expected.reversed(), label)
            guard let first = expected.first, let last = expected.last else {
                XCTAssertNil(search(rotor, from: nil, .next), label)
                continue
            }
            // VoiceOver lists a rotor's items by searching until nil, so the search must not wrap.
            XCTAssertNil(search(rotor, from: graph.nodeView(withStableID: last), .next), "\(label) ends")
            XCTAssertNil(search(rotor, from: graph.nodeView(withStableID: first), .previous), "\(label) starts")
            let lastLabel = try XCTUnwrap(graph.nodeView(withStableID: last)?.accessibilityLabel())
            XCTAssertNil(
                search(rotor, from: graph.nodeView(withStableID: last), .next, filter: lastLabel),
                "\(label) ends while filtering too"
            )
        }
        XCTAssertGreaterThan(found, 2)
        let added = try XCTUnwrap(order.first { states[$0.rawValue] == .added })
        XCTAssertFalse(try search(namedRotor("Modified", of: graph), from: nil, .next)?.stableID == added)
    }

    func testARotorStartsAfterTheCurrentNodeWhenItIsNoResult() throws {
        let view = try Review.shipping(in: self)
        let graph = view.graphView
        let order = graph.accessibilityNodeOrder
        let changed = order.filter { view.displayedNodeStates[$0.rawValue] == .modified }
        let first = try XCTUnwrap(changed.first)
        let index = try XCTUnwrap(order.firstIndex(of: first))
        let before = try XCTUnwrap(order[..<index].last, "A node reads before the first modified one")
        let rotor = try namedRotor("Modified", of: graph)
        XCTAssertEqual(search(rotor, from: graph.nodeView(withStableID: before.rawValue), .next)?.stableID, first)
        XCTAssertNil(
            search(rotor, from: graph.nodeView(withStableID: before.rawValue), .previous),
            "Nothing modified reads before it"
        )
    }

    func testASearchFromARegionGroupStartsAtTheGroup() throws {
        let view = try Review.nestedLoop()
        let graph = view.graphView
        let order = graph.accessibilityNodeOrder
        let group = try XCTUnwrap(
            Review.groups(of: graph).compactMap { $0 as? FlowGraphRegionGroup }.first { group in
                guard let first = group.members.first, let index = order.firstIndex(of: first.stableID) else {
                    return false
                }
                return index > 0
            },
            "A group reads after the first node"
        )
        let firstMember = try XCTUnwrap(group.members.first?.stableID)
        let start = try XCTUnwrap(order.firstIndex(of: firstMember))
        var checked = 0
        for label in graph.accessibilityCustomRotors().map(\.label) {
            let rotor = try namedRotor(label, of: graph)
            let results = Set(walk(rotor, .next, steps: 50))
            let atOrAfter = order[start...].first { results.contains($0.rawValue) }
            let before = order[..<start].last { results.contains($0.rawValue) }
            XCTAssertEqual(search(rotor, fromElement: group, .next)?.stableID, atOrAfter, "\(label) from the group")
            XCTAssertEqual(search(rotor, fromElement: group, .previous)?.stableID, before, "\(label) before it")
            checked += atOrAfter == nil ? 0 : 1
        }
        XCTAssertGreaterThan(checked, 0, "Some rotor finds a node in or after the group")
    }

    func testSearchingChangesNothing() throws {
        let view = try Review.shipping(in: self)
        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        let selection = view.graphView.selectedStableID
        let source = view.sourceView.textView.selectedRange()
        for label in view.graphView.accessibilityCustomRotors().map(\.label) {
            let rotor = try namedRotor(label, of: view.graphView)
            _ = walk(rotor, .next, steps: 20)
            _ = walk(rotor, .previous, steps: 20)
            _ = search(rotor, from: nil, .next, filter: "a")
        }
        XCTAssertTrue(recorder.states.isEmpty, "\(recorder.causes)")
        XCTAssertEqual(view.graphView.selectedStableID, selection)
        XCTAssertEqual(view.sourceView.textView.selectedRange(), source)
    }

    func testFocusingAResultSelectsItAsAClickWould() throws {
        let view = try Review.shipping(in: self)
        let clicked = try Review.shipping(in: self)
        let rotor = try namedRotor("Modified", of: view.graphView)
        let selected = view.graphView.selectedStableID
        let id = try XCTUnwrap(walk(rotor, .next, steps: 20).first { $0 != selected })
        let node = try XCTUnwrap(view.graphView.nodeView(withStableID: id))
        XCTAssertEqual(view.graphView.selectedStableID, selected, "The search alone selects nothing")

        let recorder = ReviewStateRecorder()
        view.delegate = recorder
        node.setAccessibilityFocused(true)
        XCTAssertEqual(view.graphView.selectedStableID, id)
        XCTAssertEqual(view.state.selectedNodeStableID, id)
        XCTAssertEqual(recorder.states.last?.selectedNodeStableID, id)
        _ = try XCTUnwrap(clicked.graphView.nodeView(withStableID: id)).accessibilityPerformPress()
        XCTAssertEqual(view.sourceView.textView.selectedRange(), clicked.sourceView.textView.selectedRange())
        XCTAssertNotEqual(view.sourceView.textView.selectedRange().length, 0, "The source shows the node")
        XCTAssertEqual(view.state, clicked.state)
        let menu = try XCTUnwrap(view.contextMenu(forNodeWithStableID: id))
        XCTAssertTrue(menu.items.contains { $0.identifier?.rawValue == "FlowDelta.Review.NodeMenu.showSource" })
    }

    func testTheUntestedRotorAppearsOnlyWhileCoverageIsOnAndSomethingIsUntested() throws {
        let view = try Review.shipping(in: self)
        let report = try XCTUnwrap(view.currentReport)
        XCTAssertFalse(view.graphView.accessibilityCustomRotors().map(\.label).contains("Untested"))

        view.setCoverage(Self.coverage(of: report, missing: [1, 10]))
        XCTAssertFalse(view.graphView.accessibilityCustomRotors().map(\.label).contains("Untested"), "Coverage is off")
        view.coverageButton.performClick(nil)
        XCTAssertEqual(view.graphView.accessibilityCustomRotors().map(\.label).last, "Untested")
        let untested = view.currentGraphNodeStableIDs.filter { id in
            let texts = view.graphView.nodeView(withStableID: id)?.badgeTexts ?? []
            return texts.contains(FlowStateCue.Badge.untested.text)
                || texts.contains(FlowStateCue.Badge.partlyTested.text)
        }
        XCTAssertFalse(untested.isEmpty)
        let expected = view.graphView.accessibilityNodeOrder.map(\.rawValue).filter(untested.contains)
        XCTAssertEqual(try walk(namedRotor("Untested", of: view.graphView), .next, steps: expected.count), expected)

        view.setCoverage(Self.coverage(of: report, missing: []))
        XCTAssertEqual(view.coverageButton.state, .on)
        XCTAssertFalse(
            view.graphView.accessibilityCustomRotors().map(\.label).contains("Untested"),
            "Nothing is untested"
        )
        view.coverageButton.performClick(nil)
        XCTAssertFalse(view.graphView.accessibilityCustomRotors().map(\.label).contains("Untested"))
    }

    func testHiddenNoiseIsNotModified() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.reducesMotionOverride = true
        try view.display(Self.formattingReport())
        let modified = { [unowned view] in
            try self.walk(self.namedRotor("Modified", of: view.graphView), .next, steps: 3).map { id in
                view.graphView.nodeView(withStableID: id)?.accessibilityLabel() ?? id
            }
        }
        let shown = try Set(modified())
        XCTAssertEqual(shown.count, 2, "\(shown)")
        XCTAssertTrue(shown.contains { $0.contains("x+1") || $0.contains("x + 1") }, "\(shown)")

        view.applyNoise(.hideFormatting)
        let hidden = try Set(modified())
        XCTAssertEqual(hidden.count, 1, "\(hidden)")
        XCTAssertTrue(hidden.allSatisfy { $0.contains("return") }, "\(hidden)")
    }

    func testRotorResultsNeverHideInACollapsedSummary() throws {
        let view = try Review.nestedLoop()
        let labels = ["Added", "Removed", "Modified", "Affected"]
        let expanded = try labels.map { try walk(namedRotor($0, of: view.graphView), .next, steps: 4) }
        view.setCollapsesUnchanged(true)
        XCTAssertFalse(view.overlays.regionCollapse.summaries.isEmpty)
        let collapsed = try labels.map { try walk(namedRotor($0, of: view.graphView), .next, steps: 4) }
        XCTAssertEqual(collapsed, expanded, "Only unchanged nodes fold, so every result stays drawn")
        XCTAssertFalse(collapsed.joined().isEmpty)
    }

    func testAFilterNarrowsTheResultsByLabel() throws {
        let view = try Review.shipping(in: self)
        let graph = view.graphView
        let rotor = try namedRotor("Modified", of: graph)
        let all = walk(rotor, .next, steps: 1)
        let label = try XCTUnwrap(all.first.flatMap { graph.nodeView(withStableID: $0)?.accessibilityLabel() })
        XCTAssertEqual(search(rotor, from: nil, .next, filter: label)?.stableID.rawValue, all.first)
        XCTAssertNil(search(rotor, from: nil, .next, filter: "no node reads like this"))
    }

    // MARK: Helpers

    private func namedRotor(_ label: String, of graph: FlowGraphView) throws -> NSAccessibilityCustomRotor {
        try XCTUnwrap(graph.accessibilityCustomRotors().first { $0.label == label }, label)
    }

    /// The node a rotor search lands on.
    private func search(
        _ rotor: NSAccessibilityCustomRotor,
        from current: FlowNodeView?,
        _ direction: NSAccessibilityCustomRotor.SearchDirection,
        filter: String = ""
    ) -> FlowNodeView? {
        search(rotor, fromElement: current, direction, filter: filter)
    }

    /// The node a rotor search from any element lands on.
    private func search(
        _ rotor: NSAccessibilityCustomRotor,
        fromElement current: (any NSAccessibilityElementProtocol)?,
        _ direction: NSAccessibilityCustomRotor.SearchDirection,
        filter: String = ""
    ) -> FlowNodeView? {
        let parameters = NSAccessibilityCustomRotor.SearchParameters()
        parameters.searchDirection = direction
        parameters.filterString = filter
        parameters.currentItem = current.map { NSAccessibilityCustomRotor.ItemResult(targetElement: $0) }
        return rotor.itemSearchDelegate?.rotor(rotor, resultFor: parameters)?.targetElement as? FlowNodeView
    }

    /// The distinct nodes a rotor lands on in up to `steps` searches from nothing, each from the last.
    private func walk(
        _ rotor: NSAccessibilityCustomRotor,
        _ direction: NSAccessibilityCustomRotor.SearchDirection,
        steps: Int
    ) -> [String] {
        var ids: [String] = []
        var current: FlowNodeView?
        for _ in 0 ..< steps {
            guard let next = search(rotor, from: current, direction), !ids.contains(next.stableID.rawValue) else {
                break
            }
            ids.append(next.stableID.rawValue)
            current = next
        }
        return ids
    }

    /// Coverage of the shipping report's target in which the 0-based lines `missing` never ran.
    private static func coverage(of report: RevisionFlowDeltaReport, missing: Set<Int>) -> FlowCoverageReport {
        let lines = (0 ..< 19).map { LineCoverage(line: $0, hits: missing.contains($0) ? 0 : 1) }
        return FlowCoverageReport(
            report: report,
            coverage: CoverageData(files: [FileCoverage(path: "Sources/Checkout/Shipping.swift", lines: lines)])
        )
    }

    /// A review of `price`, whose first statement changed only its formatting and whose return changed.
    private static func formattingReport() throws -> RevisionFlowDeltaReport {
        let old = "func price(_ x: Int) -> Int {\n    let y = x+1\n    return y * 2\n}\n"
        let new = "func price(_ x: Int) -> Int {\n    let y = x + 1\n    return y * 3\n}\n"
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: base,
            target: target,
            files: [FileComparison(
                old: SourceSnapshot(path: "Sources/Price.swift", revision: base, language: .swift, text: old),
                new: SourceSnapshot(path: "Sources/Price.swift", revision: target, language: .swift, text: new)
            )]
        ))
    }
}
