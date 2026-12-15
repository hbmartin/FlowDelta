import AppKit
import FlowDeltaAnalysis
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// Explain Change… opens a popover explaining a node in place, from the node menu, ⌘I or the Explain accessibility
/// action. Its node lines select their node, Copy copies the text, and Escape closes it and returns focus to the graph.
@MainActor
final class ReviewExplainTests: XCTestCase {
    private typealias Review = GraphAccessibilityReview

    func testTheNodeMenuOpensAnExplanationOfTheNode() throws {
        let (_, view) = try windowedReview()
        let id = try affectedNode(in: view)
        let menu = try XCTUnwrap(view.contextMenu(forNodeWithStableID: id))
        let item = try XCTUnwrap(menu.items.first { $0.identifier?.rawValue == "FlowDelta.Review.NodeMenu.explain" })
        XCTAssertEqual(item.title, "Explain Change…")
        XCTAssertEqual(item.keyEquivalent, "i")
        XCTAssertEqual(item.keyEquivalentModifierMask, .command)
        let showSource = try XCTUnwrap(menu.items.firstIndex { $0.title == "Show Source" })
        XCTAssertEqual(menu.items.firstIndex(of: item), showSource + 1)

        view.performNodeCommand(item)

        let controller = try XCTUnwrap(view.explanationController)
        XCTAssertTrue(view.explanationPopover?.popover.isShown == true)
        XCTAssertEqual(controller.explanation, try expectedExplanation(of: id, in: view))
        XCTAssertEqual(controller.explanation.node?.id.rawValue, id)
        XCTAssertEqual(controller.view.accessibilityIdentifier(), "FlowDelta.Review.Explanation")
        XCTAssertEqual(controller.view.accessibilityRole(), .group)
        XCTAssertEqual(controller.view.accessibilityLabel(), controller.lines.first?.text)
        XCTAssertNotNil(controller.view.accessibilityHelp())
        XCTAssertEqual(
            controller.lines.map(\.text).dropFirst().joined(separator: "\n"),
            FlowExplanationOutline.textLines(controller.explanation).dropFirst().map(Self.withoutConnectors)
                .joined(separator: "\n")
        )
        XCTAssertTrue(
            controller.lines.contains { $0.text.hasPrefix("Caused by") || $0.text.hasPrefix("Causes") },
            controller.lines.map(\.text).joined(separator: "\n")
        )
    }

    func testOnlyControlFlowNodesOfTheFunctionCanBeExplained() throws {
        let view = try Review.nestedLoop()
        view.setCollapsesUnchanged(true)
        let summary = try XCTUnwrap(view.overlays.regionCollapse.summaries.keys.first).rawValue
        XCTAssertFalse(explainItemExists(in: view, for: summary))
        let node = try XCTUnwrap(view.currentGraphNodeStableIDs.first { $0 != summary })
        XCTAssertTrue(explainItemExists(in: view, for: node))

        view.setPresentation(.beforeAfter)
        let old = try XCTUnwrap(view.graphView.renderedStableIDs.first)
        XCTAssertTrue(explainItemExists(in: view, for: old))
        XCTAssertEqual(
            view.graphView.nodeView(withStableID: old)?.accessibilityCustomActions()?.map(\.name),
            ["Explain"]
        )

        view.setPresentation(.calls)
        let call = try XCTUnwrap(view.graphView.renderedStableIDs.first)
        XCTAssertFalse(explainItemExists(in: view, for: call))
        XCTAssertEqual(view.graphView.nodeView(withStableID: call)?.accessibilityCustomActions() ?? [], [])
    }

    func testCommandIExplainsTheSelectedNodeWhileTheGraphHasFocus() throws {
        let (window, view) = try windowedReview()
        let id = try affectedNode(in: view)
        view.selectGraphNode(withStableID: id)
        window.makeFirstResponder(view.tableView)
        XCTAssertFalse(view.performKeyEquivalent(with: Self.commandI()), "Only the focused graph takes ⌘I")
        XCTAssertNil(view.explanationController)

        window.makeFirstResponder(view.graphView)
        XCTAssertFalse(view.performKeyEquivalent(with: Self.commandI(modifiers: [.command, .shift])))
        XCTAssertTrue(view.performKeyEquivalent(with: Self.commandI()))
        XCTAssertEqual(view.explanationController?.explanation.node?.id.rawValue, id)
    }

    func testTheExplainActionSelectsAndExplainsTheNode() throws {
        let (_, view) = try windowedReview()
        let id = try affectedNode(in: view)
        let node = try XCTUnwrap(view.graphView.nodeView(withStableID: id))
        let action = try XCTUnwrap(node.accessibilityCustomActions()?.first)
        XCTAssertEqual(action.name, "Explain")

        XCTAssertEqual(action.handler?(), true)
        XCTAssertEqual(view.graphView.selectedStableID, id)
        XCTAssertEqual(view.explanationController?.explanation.node?.id.rawValue, id)

        view.setCollapsesUnchanged(true)
        for summary in view.overlays.regionCollapse.summaries.values {
            let names = view.graphView.nodeView(withStableID: summary.id.rawValue)?.accessibilityCustomActions()
            XCTAssertEqual(names?.map(\.name), ["Expand \(summary.construct)"])
        }
    }

    func testTheExplanationShowsTheReviewsNoiseCoverageAndPaths() throws {
        let (_, view) = try windowedReview()
        let report = try XCTUnwrap(view.currentReport)
        let id = try affectedNode(in: view)
        view.applyNoise(.hideCosmetic)
        let coverage = FlowCoverageReport(
            report: report,
            coverage: CoverageData(files: [FileCoverage(
                path: "Sources/Checkout/Shipping.swift",
                lines: (0 ..< 19).map { LineCoverage(line: $0, hits: 1) }
            )])
        )
        view.setCoverage(coverage)
        view.setPathReport(FlowPathDeltaReport(report: report))
        let node = try XCTUnwrap(view.currentGraphNodeStableIDs.first { $0 == id })
        XCTAssertTrue(view.explainNode(withStableID: node, in: view.graphView))

        let explanation = try XCTUnwrap(view.explanationController?.explanation)
        XCTAssertEqual(explanation.noise, .hideCosmetic)
        XCTAssertNotNil(explanation.node?.coverage)
        XCTAssertNotNil(explanation.node?.paths)
        XCTAssertEqual(explanation, try expectedExplanation(of: id, in: view))
    }

    func testThePopoverSaysWhyCoverageIsUnknown() throws {
        let (_, view) = try windowedReview()
        let report = try XCTUnwrap(view.currentReport)
        let id = try affectedNode(in: view)
        view.setCoverage(FlowCoverageReport(report: report, coverage: CoverageData(files: [])))
        XCTAssertTrue(view.explainNode(withStableID: id, in: view.graphView))

        let controller = try XCTUnwrap(view.explanationController)
        XCTAssertEqual(controller.explanation, try expectedExplanation(of: id, in: view))
        let coverage = try XCTUnwrap(controller.explanation.node?.coverage)
        XCTAssertEqual(coverage.status, .unknown)
        let reason = try XCTUnwrap(coverage.reason)
        XCTAssertTrue(reason.hasPrefix("No coverage file matches Sources/Checkout/Shipping.swift"), reason)
        XCTAssertTrue(
            controller.lines.contains { $0.text == "Coverage: unknown. \(reason)" },
            controller.lines.map(\.text).joined(separator: "\n")
        )
    }

    func testCoverageAndPathsOfAnotherRevisionRangeAreNotExplained() throws {
        let (_, view) = try windowedReview()
        let first = try XCTUnwrap(view.currentReport)
        view.setCoverage(FlowCoverageReport(
            report: first,
            coverage: CoverageData(files: [FileCoverage(
                path: "Sources/Checkout/Shipping.swift",
                lines: (0 ..< 19).map { LineCoverage(line: $0, hits: 1) }
            )])
        ))
        view.setPathReport(FlowPathDeltaReport(report: first))
        XCTAssertTrue(try view.explainNode(withStableID: affectedNode(in: view), in: view.graphView))
        XCTAssertNotNil(view.explanationController?.explanation.node?.coverage, "The first report's own coverage")
        XCTAssertNotNil(view.explanationController?.explanation.node?.paths, "The first report's own paths")
        view.closeExplanation(returningFocus: false)

        // The same files between other revisions: the host has not yet replaced the first report's coverage or paths.
        let second = RevisionFlowDeltaReport(
            base: RevisionIdentity("other-base"),
            target: RevisionIdentity("other-target"),
            files: first.files
        )
        view.display(second)
        XCTAssertNotNil(view.overlays.coverage)
        XCTAssertNotNil(view.overlays.paths)
        let id = try affectedNode(in: view)
        XCTAssertTrue(view.explainNode(withStableID: id, in: view.graphView))
        let explanation = try XCTUnwrap(view.explanationController?.explanation)
        XCTAssertNil(explanation.node?.coverage)
        XCTAssertNil(explanation.node?.paths)
        let file = try XCTUnwrap(view.currentFile)
        let function = try XCTUnwrap(file.functionDeltas.first { $0.id == view.currentFunction?.id })
        XCTAssertEqual(
            explanation,
            try FlowExplainer(report: second, options: FlowExplainOptions(noise: view.noisePolicy))
                .explain(node: StableID(rawValue: id), in: function, of: file)
        )
    }

    func testBeforeAfterExplainsTheNodeOfTheSideAsked() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.reducesMotionOverride = true
        let (report, removed, added) = try Self.sharedNodeIDReport()
        view.display(report)
        view.setPresentation(.beforeAfter)
        let shared = try XCTUnwrap(removed.old?.id)
        XCTAssertEqual(added.new?.id, shared, "The base and target nodes share an ID")
        XCTAssertTrue(view.graphView.containsNode(withStableID: shared.rawValue))
        XCTAssertTrue(view.comparisonGraphView.containsNode(withStableID: shared.rawValue))

        XCTAssertEqual(view.explainableNodeID(shared.rawValue, in: view.graphView), removed.id)
        XCTAssertEqual(view.explainableNodeID(shared.rawValue, in: view.comparisonGraphView), added.id)
        XCTAssertEqual(view.explanation(ofNode: shared.rawValue, in: view.graphView)?.node?.id, removed.id)
        XCTAssertEqual(view.explanation(ofNode: shared.rawValue, in: view.comparisonGraphView)?.node?.id, added.id)
        XCTAssertEqual(view.explanation(ofNode: shared.rawValue, in: view.graphView)?.side, .base)
        XCTAssertEqual(view.explanation(ofNode: shared.rawValue, in: view.comparisonGraphView)?.side, .target)

        view.setPresentation(.delta)
        XCTAssertNil(view.explainableNodeID(shared.rawValue, in: view.graphView), "Delta draws delta IDs")
        XCTAssertEqual(view.explainableNodeID(added.id.rawValue, in: view.graphView), added.id)
    }

    func testBeforeAndAfterDescribeTheirOwnMatchedStatement() throws {
        let view = try Review.shipping(in: self)
        let function = try XCTUnwrap(view.currentFunction)
        let match = try XCTUnwrap(function.nodes.first { $0.old?.label == "if item.isTaxable" })
        let old = try XCTUnwrap(match.old)
        let new = try XCTUnwrap(match.new)
        view.setPresentation(.beforeAfter)

        for (graph, node, linePrefix) in [
            (view.graphView, old, "base line"),
            (view.comparisonGraphView, new, "line")
        ] {
            let explanation = try XCTUnwrap(view.explanation(ofNode: node.id.rawValue, in: graph))
            let lines = ReviewExplanationController.lines(for: explanation).map(\.text)
            let line = try XCTUnwrap(node.sourceRanges.first).start.line + 1
            XCTAssertTrue(lines[0].contains("Explanation of `\(node.label)`"), "\(lines)")
            XCTAssertTrue(lines
                .contains { $0.hasPrefix("Node: `\(node.label)`") && $0.contains("\(linePrefix) \(line)") })
        }
    }

    func testNodeLinesAreButtonsThatSelectTheirNode() throws {
        let (window, view) = try windowedReview()
        let id = try affectedNode(in: view)
        XCTAssertTrue(view.explainNode(withStableID: id, in: view.graphView))
        let controller = try XCTUnwrap(view.explanationController)
        let linked = controller.lines.indices.filter { controller.lines[$0].nodeID != nil }
        XCTAssertFalse(linked.isEmpty)
        let index = try XCTUnwrap(linked.first { controller.lines[$0].nodeID?.rawValue != id })
        let button = try XCTUnwrap(controller.lineViews[index] as? NSButton)
        let target = try XCTUnwrap(controller.lines[index].nodeID).rawValue
        XCTAssertEqual(button.accessibilityRole(), .button)
        XCTAssertEqual(button.title, controller.lines[index].text)
        XCTAssertEqual(button.identifier?.rawValue, "FlowDelta.Review.Explanation.Node.\(target)")
        XCTAssertNotNil(button.toolTip)
        XCTAssertTrue(controller.lines.indices.filter { controller.lines[$0].nodeID == nil }.allSatisfy {
            (controller.lineViews[$0] as? NSTextField)?.isSelectable == true
        })

        button.performClick(nil)
        XCTAssertNil(view.explanationPopover)
        XCTAssertEqual(view.graphView.selectedStableID, target)
        XCTAssertEqual(view.state.selectedNodeStableID, target)
        XCTAssertTrue(window.firstResponder === view.graphView)
    }

    func testBeforeAndAfterExplanationNavigationPrefersTheOriginatingPane() throws {
        let (window, view) = try windowedReview()
        let function = try XCTUnwrap(view.currentFunction)
        let condition = try XCTUnwrap(function.nodes.first { $0.old?.label == "if item.isTaxable" })
        let oldCondition = try XCTUnwrap(condition.old)
        let newCondition = try XCTUnwrap(condition.new)
        let destination = try XCTUnwrap(function.nodes.first { $0.old?.label == "total += item.price + item.tax" })
        let oldDestination = try XCTUnwrap(destination.old)
        let newDestination = try XCTUnwrap(destination.new)
        view.setPresentation(.beforeAfter)

        for (graph, source, target) in [
            (view.graphView, oldCondition, oldDestination),
            (view.comparisonGraphView, newCondition, newDestination)
        ] {
            XCTAssertTrue(view.explainNode(withStableID: source.id.rawValue, in: graph))
            let controller = try XCTUnwrap(view.explanationController)
            let line = try XCTUnwrap(controller.lines.firstIndex { $0.nodeID == destination.id })
            let link = try XCTUnwrap(controller.lineViews[line] as? NSButton)
            link.performClick(nil)

            XCTAssertNil(view.explanationPopover)
            XCTAssertEqual(graph.selectedStableID, target.id.rawValue)
            XCTAssertTrue(window.firstResponder === graph)
        }
    }

    func testAnExplanationTracksAnAppKitPopoverClose() throws {
        let (_, view) = try windowedReview()
        let id = try affectedNode(in: view)
        XCTAssertTrue(view.explainNode(withStableID: id, in: view.graphView))
        let popover = try XCTUnwrap(view.explanationPopover?.popover)

        popover.close()

        XCTAssertNil(view.explanationPopover)
        XCTAssertNil(view.explanationController)
    }

    func testEscapeClosesItAndReturnsFocusToTheGraph() throws {
        let (window, view) = try windowedReview()
        let id = try affectedNode(in: view)
        window.makeFirstResponder(view.tableView)
        XCTAssertTrue(view.explainNode(withStableID: id, in: view.graphView))
        let controller = try XCTUnwrap(view.explanationController)
        let popoverWindow = try XCTUnwrap(controller.view.window, "The popover is on screen")
        XCTAssertFalse(popoverWindow === window)
        XCTAssertTrue(popoverWindow.firstResponder === controller.view, "The explanation has focus")

        popoverWindow.sendEvent(Self.escape(in: popoverWindow))
        XCTAssertNil(view.explanationPopover)
        XCTAssertTrue(window.firstResponder === view.graphView)
        XCTAssertEqual(view.graphView.selectedStableID, id)

        XCTAssertTrue(view.explainNode(withStableID: id, in: view.graphView))
        let reopened = try XCTUnwrap(view.explanationController)
        let label = try XCTUnwrap(reopened.lineViews.compactMap { $0 as? NSTextField }.first)
        window.makeFirstResponder(view.tableView)
        XCTAssertTrue(reopened.control(
            label,
            textView: NSTextView(),
            doCommandBy: #selector(NSResponder.cancelOperation(_:))
        ), "Escape in a selected line closes it too")
        XCTAssertNil(view.explanationPopover)
        XCTAssertTrue(window.firstResponder === view.graphView)
    }

    func testCopyAndReadingOrderAndAppearance() throws {
        let (window, view) = try windowedReview()
        let pasteboard = RecordingReviewPasteboard()
        view.pasteboardWriter = pasteboard.write
        window.appearance = NSAppearance(named: .darkAqua)
        let id = try affectedNode(in: view)
        XCTAssertTrue(view.explainNode(withStableID: id, in: view.graphView))
        let controller = try XCTUnwrap(view.explanationController)

        XCTAssertEqual(controller.copyButton.identifier?.rawValue, "FlowDelta.Review.Explanation.Copy")
        XCTAssertEqual(controller.copyButton.accessibilityLabel(), "Copy Explanation")
        XCTAssertNotNil(controller.copyButton.toolTip)
        controller.copyButton.performClick(nil)
        XCTAssertEqual(pasteboard.contents, FlowExplanationOutline.text(controller.explanation))

        let read = Self.leaves(of: controller.view).map { element -> String in
            (element as? NSButton)?.title ?? (element as? NSTextField)?.stringValue ?? ""
        }
        XCTAssertEqual(read, controller.lines.map(\.text) + ["Copy"])

        XCTAssertEqual(controller.view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .darkAqua)
        let labels = controller.lineViews.compactMap { $0 as? NSTextField }
        XCTAssertTrue(labels.allSatisfy { $0.textColor == .labelColor || $0.textColor == .secondaryLabelColor })
        window.appearance = NSAppearance(named: .aqua)
        XCTAssertEqual(controller.view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .aqua)
    }

    // MARK: Helpers

    private func windowedReview() throws -> (NSWindow, FlowDeltaReviewView) {
        let view = try Review.shipping(in: self)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFront(nil)
        view.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in
            view.closeExplanation(returningFocus: false)
            window.close()
        }
        return (window, view)
    }

    /// A node the change affects, whose explanation names its triggers.
    private func affectedNode(in view: FlowDeltaReviewView) throws -> String {
        try XCTUnwrap(view.graphView.accessibilityNodeOrder.map(\.rawValue).first {
            view.displayedNodeStates[$0] == .affected
        })
    }

    private func expectedExplanation(of id: String, in view: FlowDeltaReviewView) throws -> FlowExplanation {
        let report = try XCTUnwrap(view.currentReport)
        let file = try XCTUnwrap(view.currentFile)
        let function = try XCTUnwrap(file.functionDeltas.first { $0.id == view.currentFunction?.id })
        let explainer = FlowExplainer(report: report, options: FlowExplainOptions(
            noise: view.noisePolicy,
            coverage: view.overlays.coverage,
            paths: view.overlays.paths
        ))
        return try explainer.explain(node: StableID(rawValue: id), in: function, of: file)
    }

    /// A review of `pick`, whose `defer` gave way to a `do`-`catch`, rewritten so a removed base node and an added
    /// target node share a graph ID, as two revisions' independent IDs may.
    private static func sharedNodeIDReport() throws
        -> (report: RevisionFlowDeltaReport, removed: FlowNodeDelta, added: FlowNodeDelta)
    {
        let old = "func pick() -> Int {\n    defer { cleanup() }\n    return 0\n}\n"
        let new = "func pick() -> Int {\n    do { try run() } catch { recover() }\n    return 0\n}\n"
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let analyzed = try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: base,
            target: target,
            files: [FileComparison(
                old: SourceSnapshot(path: "Sources/Pick.swift", revision: base, language: .swift, text: old),
                new: SourceSnapshot(path: "Sources/Pick.swift", revision: target, language: .swift, text: new)
            )]
        ))
        let nodes = try XCTUnwrap(analyzed.files.first?.functionDeltas.first?.nodes)
        let removedID = try XCTUnwrap(nodes.first { $0.state == .removed }?.old?.id, "\(nodes.map(\.state))")
        let addedID = try XCTUnwrap(nodes.first { $0.state == .added }?.new?.id, "\(nodes.map(\.state))")
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(analyzed), encoding: .utf8))
        let report = try JSONDecoder().decode(
            RevisionFlowDeltaReport.self,
            from: Data(json.replacingOccurrences(of: addedID.rawValue, with: removedID.rawValue).utf8)
        )
        let rewritten = try XCTUnwrap(report.files.first?.functionDeltas.first?.nodes)
        return try (
            report,
            XCTUnwrap(rewritten.first { $0.old?.id == removedID }),
            XCTUnwrap(rewritten.first { $0.new?.id == removedID })
        )
    }

    private func explainItemExists(in view: FlowDeltaReviewView, for id: String) -> Bool {
        view.contextMenu(forNodeWithStableID: id)?.items.contains {
            $0.identifier?.rawValue == "FlowDelta.Review.NodeMenu.explain"
        } == true
    }

    /// A tree line without its `├─`, `└─` and `│` connectors.
    private static func withoutConnectors(_ line: String) -> String {
        String(line.drop { "├└│─ ".contains($0) })
    }

    /// The controls and labels under `view`, in subview order.
    private static func leaves(of view: NSView) -> [NSView] {
        if view is NSButton || view is NSTextField {
            return [view]
        }
        return view.subviews.flatMap(leaves(of:))
    }

    private static func escape(in window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        )!
    }

    private static func commandI(modifiers: NSEvent.ModifierFlags = .command) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: modifiers.contains(.shift) ? "I" : "i",
            charactersIgnoringModifiers: modifiers.contains(.shift) ? "I" : "i",
            isARepeat: false,
            keyCode: 34
        )!
    }
}
