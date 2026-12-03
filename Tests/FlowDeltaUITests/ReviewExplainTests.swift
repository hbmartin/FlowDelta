import AppKit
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

    func testEscapeClosesItAndReturnsFocusToTheGraph() throws {
        let (window, view) = try windowedReview()
        let id = try affectedNode(in: view)
        window.makeFirstResponder(view.tableView)
        XCTAssertTrue(view.explainNode(withStableID: id, in: view.graphView))
        let controller = try XCTUnwrap(view.explanationController)
        controller.cancelOperation(nil)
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
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("FlowDelta.ReviewExplainTests.\(UUID().uuidString)"))
        view.pasteboard = pasteboard
        window.appearance = NSAppearance(named: .darkAqua)
        let id = try affectedNode(in: view)
        XCTAssertTrue(view.explainNode(withStableID: id, in: view.graphView))
        let controller = try XCTUnwrap(view.explanationController)

        XCTAssertEqual(controller.copyButton.identifier?.rawValue, "FlowDelta.Review.Explanation.Copy")
        XCTAssertEqual(controller.copyButton.accessibilityLabel(), "Copy Explanation")
        XCTAssertNotNil(controller.copyButton.toolTip)
        controller.copyButton.performClick(nil)
        XCTAssertEqual(pasteboard.string(forType: .string), FlowExplanationOutline.text(controller.explanation))

        let read = Self.leaves(of: controller.view).map { element -> String in
            (element as? NSButton)?.title ?? (element as? NSTextField)?.stringValue ?? ""
        }
        XCTAssertEqual(read, controller.lines.map(\.text) + ["Copy"])

        XCTAssertEqual(controller.view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .darkAqua)
        let labels = controller.lineViews.compactMap { $0 as? NSTextField }
        XCTAssertTrue(labels.allSatisfy { $0.textColor == .labelColor || $0.textColor == .secondaryLabelColor })
        window.appearance = NSAppearance(named: .aqua)
        XCTAssertEqual(controller.view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .aqua)
        pasteboard.releaseGlobally()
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
