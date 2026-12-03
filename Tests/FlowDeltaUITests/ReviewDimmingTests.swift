import AppKit
import FlowDeltaAnalysis
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// A path or a slice dims the nodes outside it by drawing them in solid colors laid over the canvas, not by fading
/// them, so the edges under a dimmed node stay hidden and its label stays readable.
@MainActor
final class ReviewDimmingTests: XCTestCase {
    func testAPathDrawsTheNodesOutsideItOpaqueWithReadableLabels() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let (view, report) = try makeReview(in: appearance)
            let undimmed = drawnColors(in: view)
            view.setPathReport(FlowPathDeltaReport(report: report))
            view.pathsPopUp.selectItem(at: 2)
            view.pathsPopUp.sendAction(view.pathsPopUp.action, to: view.pathsPopUp.target)

            let emphasized = try XCTUnwrap(view.emphasizedGraphNodeStableIDs)
            assertDimming(in: view, outside: emphasized, comparedWith: undimmed, appearance)
        }
    }

    func testASliceDrawsTheNodesOutsideItOpaqueWithReadableLabels() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let (view, _) = try makeReview(in: appearance)
            let undimmed = drawnColors(in: view)
            let start = try XCTUnwrap(view.currentProjection?.graph.nodes.first { $0.label.hasPrefix("return 0") })
            view.selectGraphNode(withStableID: start.id.rawValue)
            view.setSlice(.backward)

            let emphasized = try XCTUnwrap(view.emphasizedGraphNodeStableIDs)
            assertDimming(in: view, outside: emphasized, comparedWith: undimmed, appearance)
        }
    }

    func testClearingTheEmphasisRestoresEachNodesColors() throws {
        let (view, report) = try makeReview(in: .aqua)
        let undimmed = drawnColors(in: view)
        view.setPathReport(FlowPathDeltaReport(report: report))
        view.pathsPopUp.selectItem(at: 2)
        view.pathsPopUp.sendAction(view.pathsPopUp.action, to: view.pathsPopUp.target)
        view.pathsPopUp.selectItem(at: 0)
        view.pathsPopUp.sendAction(view.pathsPopUp.action, to: view.pathsPopUp.target)

        XCTAssertNil(view.emphasizedGraphNodeStableIDs)
        XCTAssertEqual(drawnColors(in: view), undimmed)
        for id in view.currentGraphNodeStableIDs {
            XCTAssertEqual(view.graphView.nodeView(withStableID: id)?.isDimmed, false, id)
        }
    }

    // MARK: Helpers

    private struct NodeColors: Equatable {
        let fill: CGColor?
        let stroke: CGColor?
        let label: CGColor?
    }

    private func makeReview(in appearance: NSAppearance.Name) throws -> (FlowDeltaReviewView, RevisionFlowDeltaReport) {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.reducesMotionOverride = true
        view.appearance = NSAppearance(named: appearance)
        let report = try makeShippingReport()
        view.display(report)
        return (view, report)
    }

    private func drawnColors(in view: FlowDeltaReviewView) -> [String: NodeColors] {
        Dictionary(uniqueKeysWithValues: view.currentGraphNodeStableIDs.compactMap { id in
            view.graphView.nodeView(withStableID: id).map { node in
                (id, NodeColors(
                    fill: node.fillLayer.fillColor,
                    stroke: node.outlineLayer.strokeColor,
                    label: node.labelLayer.foregroundColor
                ))
            }
        })
    }

    private func assertDimming(
        in view: FlowDeltaReviewView,
        outside emphasized: Set<String>,
        comparedWith undimmed: [String: NodeColors],
        _ appearance: NSAppearance.Name,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let canvas = view.graphView.layer?.backgroundColor.flatMap(NSColor.init(cgColor:))
        let dimmedIDs = view.currentGraphNodeStableIDs.filter { !emphasized.contains($0) }
        XCTAssertFalse(dimmedIDs.isEmpty, "\(appearance.rawValue): something is dimmed", file: file, line: line)
        XCTAssertFalse(emphasized.isEmpty, file: file, line: line)
        for id in view.currentGraphNodeStableIDs {
            guard let node = view.graphView.nodeView(withStableID: id) else {
                XCTFail("No node \(id)", file: file, line: line)
                continue
            }
            let context = "\(appearance.rawValue) \(node.accessibilityLabel() ?? id)"
            XCTAssertEqual(node.rootLayer.opacity, 1, "\(context): drawn opaque", file: file, line: line)
            XCTAssertEqual(node.isDimmed, !emphasized.contains(id), context, file: file, line: line)
            guard node.isDimmed else {
                XCTAssertEqual(drawnColors(in: view)[id], undimmed[id], context, file: file, line: line)
                continue
            }
            let fill = node.fillLayer.fillColor.flatMap(NSColor.init(cgColor:))
            XCTAssertEqual(fill?.alphaComponent, 1, "\(context): an opaque fill", file: file, line: line)
            XCTAssertNotEqual(node.fillLayer.fillColor, undimmed[id]?.fill, context, file: file, line: line)
            if let canvas, let stroke = node.outlineLayer.strokeColor.flatMap(NSColor.init(cgColor:)),
               let undimmedStroke = undimmed[id]?.stroke.flatMap(NSColor.init(cgColor:))
            {
                XCTAssertLessThan(
                    FlowPalette.contrast(stroke, canvas) ?? 0,
                    FlowPalette.contrast(undimmedStroke, canvas) ?? 0,
                    "\(context): the outline recedes toward the canvas",
                    file: file,
                    line: line
                )
                XCTAssertEqual(stroke.alphaComponent, 1, context, file: file, line: line)
            }
            var fills = [node.fillLayer.fillColor]
            if !node.halfFillLayer.isHidden {
                fills.append(node.halfFillLayer.fillColor)
            }
            for fill in fills.compactMap(\.self).map(NSColor.init(cgColor:)).compactMap(\.self) {
                let label = node.labelLayer.foregroundColor.flatMap(NSColor.init(cgColor:))
                XCTAssertGreaterThanOrEqual(
                    label.flatMap { FlowPalette.contrast($0, fill) } ?? 0,
                    3,
                    "\(context): the label stays readable",
                    file: file,
                    line: line
                )
            }
            for badge in node.badgeLayers {
                let text = (badge.sublayers?.first as? CATextLayer)?.foregroundColor.flatMap(NSColor.init(cgColor:))
                let background = badge.backgroundColor.flatMap(NSColor.init(cgColor:))
                XCTAssertEqual(background?.alphaComponent, 1, context, file: file, line: line)
                XCTAssertGreaterThanOrEqual(
                    text.flatMap { text in background.flatMap { FlowPalette.contrast(text, $0) } } ?? 0,
                    3,
                    "\(context): the badge \(badge.name ?? "") stays readable",
                    file: file,
                    line: line
                )
            }
        }
    }
}
