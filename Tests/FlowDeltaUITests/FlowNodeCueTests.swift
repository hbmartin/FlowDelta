import AppKit
import FlowDeltaCore
import FlowDeltaLayout
@testable import FlowDeltaUI
import XCTest

/// Each node draws its state's cue as well as its color, in light and dark appearance, and selection adds a ring
/// without hiding either.
@MainActor
final class FlowNodeCueTests: XCTestCase {
    private let appearances: [NSAppearance.Name] = [.aqua, .darkAqua]

    func testEachStateDrawsItsCueInBothAppearances() throws {
        for name in appearances {
            let view = try makeView(appearance: name)
            let palette = FlowPalette.resolved(for: view.effectiveAppearance)

            let added = try node("added", in: view)
            XCTAssertEqual(added.badgeTexts, ["+"], "\(name)")
            XCTAssertNil(added.outlineLayer.lineDashPattern)
            XCTAssertTrue(added.ringLayer.isHidden)
            XCTAssertTrue(added.halfFillLayer.isHidden)

            let removed = try node("removed", in: view)
            XCTAssertEqual(removed.badgeTexts, ["\u{2212}"], "\(name)")
            XCTAssertEqual(removed.outlineLayer.lineDashPattern, FlowNodeView.dashedPattern)

            let modified = try node("modified", in: view)
            XCTAssertFalse(modified.halfFillLayer.isHidden, "\(name)")
            assertColor(modified.halfFillLayer.fillColor, palette.halfFill(for: .modified), "\(name)")
            XCTAssertEqual(modified.badgeTexts, [])

            let affected = try node("affected", in: view)
            XCTAssertFalse(affected.ringLayer.isHidden, "\(name)")
            assertColor(affected.ringLayer.strokeColor, palette.stroke(for: .affected), "\(name)")

            let retained = try node("retained", in: view)
            XCTAssertEqual(retained.badgeTexts, [])
            XCTAssertTrue(retained.ringLayer.isHidden)
            XCTAssertTrue(retained.halfFillLayer.isHidden)
            XCTAssertNil(retained.outlineLayer.lineDashPattern)

            for state in DeltaState.allCases {
                let nodeView = try node(state.rawValue, in: view)
                assertColor(
                    nodeView.fillLayer.fillColor,
                    palette.fill(for: state, kind: .basicBlock),
                    "\(name) \(state)"
                )
                assertColor(nodeView.outlineLayer.strokeColor, palette.stroke(for: state), "\(name) \(state)")
                assertColor(nodeView.labelLayer.foregroundColor, palette.label, "\(name) \(state)")
            }
        }
    }

    func testLowConfidenceCoverageAndSummaryCuesAreDrawn() throws {
        for name in appearances {
            let view = try makeView(appearance: name)
            let palette = FlowPalette.resolved(for: view.effectiveAppearance)

            let guess = try node("guess", in: view)
            XCTAssertEqual(guess.outlineLayer.lineDashPattern, FlowNodeView.dottedPattern, "\(name)")

            let untested = try node("untested", in: view)
            XCTAssertEqual(untested.badgeTexts, ["+", "untested"], "\(name)")
            assertColor(untested.badgeLayers.last?.backgroundColor, palette.badgeFill(.untested), "\(name)")

            let summary = try node("summary", in: view)
            XCTAssertFalse(summary.stackLayer.isHidden, "\(name)")
            XCTAssertEqual(summary.stackLayer.sublayers?.count, 2)
            XCTAssertEqual(summary.badgeTexts, ["7 nodes"])
            XCTAssertTrue(try node("retained", in: view).stackLayer.isHidden)
        }
    }

    /// Drawn, with its round caps, the low-confidence outline is a row of dots with gaps as wide as they are, unlike
    /// the removed node's dashes and the data-dependency edges' short dashes.
    func testTheLowConfidenceOutlineDrawsAsDots() throws {
        let view = try makeView(appearance: .aqua)
        let dots = try strokeRuns(of: node("guess", in: view))
        let dashes = try strokeRuns(of: node("removed", in: view))

        XCTAssertLessThanOrEqual(dots.on, 2.5, "Each dot is about as long as the line is wide: \(dots)")
        XCTAssertGreaterThanOrEqual(dots.off, 0.75 * dots.on, "Gaps as wide as the dots: \(dots)")
        XCTAssertGreaterThanOrEqual(dashes.on, 2.5 * dots.on, "Removed dashes \(dashes) vs dots \(dots)")
        let dataDash = CGFloat(truncating: FlowGraphView.dataDependencyDashPattern[0]) + FlowGraphView.edgeLineWidth
        XCTAssertGreaterThanOrEqual(dataDash, 1.5 * dots.on, "Data edges' round-capped dashes \(dataDash) vs dots")
    }

    func testSelectionAddsARingWithoutReplacingTheCue() throws {
        let view = try makeView(appearance: .aqua)
        let removed = try node("removed", in: view)
        let stroke = removed.outlineLayer.strokeColor
        let fill = removed.fillLayer.fillColor
        XCTAssertTrue(removed.selectionLayer.isHidden)

        view.selectNode(withStableID: "removed")

        XCTAssertFalse(removed.selectionLayer.isHidden)
        XCTAssertEqual(removed.outlineLayer.lineDashPattern, FlowNodeView.dashedPattern)
        XCTAssertEqual(removed.outlineLayer.strokeColor, stroke)
        XCTAssertEqual(removed.fillLayer.fillColor, fill)
        XCTAssertEqual(removed.badgeTexts, ["\u{2212}"])
        let rootSublayers = removed.layer?.sublayers ?? []
        XCTAssertGreaterThan(
            rootSublayers.firstIndex { $0 === removed.selectionLayer } ?? -1,
            rootSublayers.firstIndex { $0 === removed.outlineLayer } ?? .max,
            "The selection ring is drawn over the outline"
        )

        view.selectNode(withStableID: nil)
        XCTAssertTrue(removed.selectionLayer.isHidden)
    }

    func testRestylingANodeChangesItAtOnce() throws {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 600, height: 1600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let view = try makeView(appearance: .aqua)
        window.contentView?.addSubview(view)
        window.orderFront(nil)
        CATransaction.flush()
        let removed = try node("removed", in: view)
        let graph = ControlFlowGraph(
            entityID: StableID(rawValue: "restyle"),
            nodes: [FlowNode(id: removed.stableID, kind: .basicBlock, label: "now added", sourceOrder: 0)],
            edges: [],
            entryID: removed.stableID,
            exitID: removed.stableID,
            errorExitID: removed.stableID
        )
        let layout = DominatorAnchoredLayout().layout(graph: graph)

        view.display(graph: graph, layout: layout, decorations: [removed.stableID: FlowNodeDecoration(state: .added)])
        view.selectNode(withStableID: removed.stableID.rawValue)

        let layers = [removed.fillLayer, removed.outlineLayer, removed.labelLayer, removed.selectionLayer]
        for layer in layers {
            XCTAssertNil(layer.animationKeys(), layer.name ?? "")
        }
        window.close()
    }

    func testChangingAppearanceRecolorsNodesAndEdges() throws {
        let view = try makeView(appearance: .aqua)
        let added = try node("added", in: view)
        assertColor(added.fillLayer.fillColor, FlowPalette.light.fill(for: .added, kind: .basicBlock), "light")
        let lightEdges = view.edgeStrokeColors

        view.appearance = NSAppearance(named: .darkAqua)

        assertColor(added.fillLayer.fillColor, FlowPalette.dark.fill(for: .added, kind: .basicBlock), "dark")
        assertColor(added.labelLayer.foregroundColor, FlowPalette.dark.label, "dark")
        XCTAssertNotEqual(view.edgeStrokeColors, lightEdges)
    }

    func testLabelsAreVerticallyCentered() throws {
        let view = try makeView(appearance: .aqua)
        for id in ["added", "summary", "long"] {
            let nodeView = try node(id, in: view)
            XCTAssertEqual(nodeView.labelLayer.frame.midY, nodeView.bounds.midY, accuracy: 0.5, id)
            XCTAssertLessThan(nodeView.labelLayer.frame.height, nodeView.bounds.height, id)
        }
        let long = try node("long", in: view)
        XCTAssertEqual((long.labelLayer.string as? String)?.split(separator: "\n").count, 3)
    }

    func testAccessibilityLabelsLeadWithTheStateAndHelpNamesTheCues() throws {
        let view = try makeView(appearance: .aqua)

        let added = try node("added", in: view)
        XCTAssertEqual(added.accessibilityLabel(), "Added. guard !items.isEmpty")
        XCTAssertEqual(added.accessibilityHelp(), "Flow node state: added. Cues: plus badge.")

        let guess = try node("guess", in: view)
        XCTAssertEqual(guess.accessibilityLabel(), "Modified. if item.requiresTax")
        XCTAssertEqual(
            guess.accessibilityHelp(),
            "Flow node state: modified. Cues: half fill, low-confidence pairing. Paired by syntax mapping, score 0.55."
        )

        let plain = FlowGraphView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        let graph = makeGraph(ids: ["entry", "work"])
        plain.display(graph: graph, layout: DominatorAnchoredLayout().layout(graph: graph))
        let work = try XCTUnwrap(plain.nodeView(withStableID: "work"))
        XCTAssertEqual(work.accessibilityLabel(), "work label")
        XCTAssertEqual(work.accessibilityHelp(), "Control-flow node")
    }

    /// The review forces Aqua, but a host may choose Dark Aqua, before or after it shows a report. Set
    /// `FLOWDELTA_M7_CUE_SCREENSHOT_DIR` to keep an image of the dark review.
    func testTheReviewDrawsItsGraphAndLegendInDarkWhenTheHostAllowsIt() throws {
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        try view.display(makeShippingReport())
        view.appearance = NSAppearance(named: .darkAqua)
        view.layoutSubtreeIfNeeded()

        let projection = try XCTUnwrap(view.currentProjection)
        for node in projection.graph.nodes {
            let nodeView = try XCTUnwrap(view.graphView.nodeView(withStableID: node.id.rawValue), node.label)
            let fill = FlowPalette.dark.fill(for: projection.states[node.id], kind: node.kind)
            assertColor(nodeView.fillLayer.fillColor, fill, node.label)
            assertColor(nodeView.labelLayer.foregroundColor, FlowPalette.dark.label, node.label)
        }
        let swatches = view.descendants(of: LegendSwatch.self)
        XCTAssertEqual(swatches.map(\.state), [.added, .removed, .modified, .affected])
        for swatch in swatches {
            XCTAssertEqual(FlowPalette.resolved(for: swatch.effectiveAppearance), .dark)
        }
        assertColor(view.sourceView.layer?.backgroundColor, FlowPalette.dark.sourceHeader, "source title area")
        let code = try XCTUnwrap(view.sourceView.textView.textStorage)
        let foreground = try XCTUnwrap(code.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        let background = view.sourceView.textView.backgroundColor
        var contrast = 0.0
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            contrast = FlowPalette.contrast(
                NSColor(cgColor: foreground.cgColor) ?? foreground,
                NSColor(cgColor: background.cgColor) ?? background
            ) ?? 0
        }
        XCTAssertGreaterThanOrEqual(contrast, 4.5, "Code follows the appearance")

        if let directory = ProcessInfo.processInfo.environment["FLOWDELTA_M7_CUE_SCREENSHOT_DIR"],
           let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        {
            view.cacheDisplay(in: view.bounds, to: representation)
            if let data = representation.representation(using: .png, properties: [:]) {
                try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("review-dark.png"))
            }
        }
    }

    func testJoinNodesAreDrawnAsCapsules() throws {
        let view = try makeView(appearance: .aqua)
        let join = try node("join", in: view)
        let statement = try node("retained", in: view)

        XCTAssertEqual(join.cornerRadius, join.bounds.height / 2)
        XCTAssertEqual(statement.cornerRadius, FlowNodeView.cornerRadius)
        XCTAssertNil(join.outlineLayer.lineDashPattern, "A join's 0.5 mapping score is no pairing doubt")
        XCTAssertEqual(join.accessibilityHelp(), "Flow node state: unchanged. Paired by its role and owner.")
    }

    /// Renders every cue in both appearances. Set `FLOWDELTA_M7_CUE_SCREENSHOT_DIR` to keep the images.
    func testCueSheetRendersInBothAppearances() throws {
        for name in appearances {
            let view = try makeView(appearance: name)
            let representation = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: representation)
            XCTAssertGreaterThan(representation.pixelsWide, 0)
            if let directory = ProcessInfo.processInfo.environment["FLOWDELTA_M7_CUE_SCREENSHOT_DIR"],
               let data = representation.representation(using: .png, properties: [:])
            {
                let url = URL(fileURLWithPath: directory).appendingPathComponent("cues-\(name.rawValue).png")
                try data.write(to: url, options: .atomic)
            }
        }
    }

    /// The function title truncates last: at the review's usual size the legend gives up its names first and keeps
    /// its swatches, and it shows the names again when there is room.
    func testTheFunctionTitleKeepsItsTextBeforeTheLegendKeepsItsNames() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        addTeardownBlock { window.close() }
        let view = FlowDeltaReviewView(frame: NSRect(x: 0, y: 0, width: 1280, height: 820))
        view.autoresizingMask = [.width, .height]
        window.contentView = NSView(frame: view.frame)
        window.contentView?.addSubview(view)
        try view.display(makeShippingReport())
        window.layoutIfNeeded()

        let title = view.functionLabel
        let legend = try XCTUnwrap(view.descendants(of: NSView.self).first {
            $0.accessibilityIdentifier() == "FlowDelta.Review.Legend"
        })
        func visibleNames() -> [String] {
            legend.descendants(of: NSTextField.self).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
        }
        func assertTitleIsWhole(_ width: CGFloat, line: UInt = #line) {
            let needed = title.intrinsicContentSize.width
            XCTAssertGreaterThanOrEqual(
                title.frame.width,
                needed - 0.5,
                "at \(width): \(title.stringValue)",
                line: line
            )
            let titleFrame = title.convert(title.bounds, to: view)
            XCTAssertLessThanOrEqual(titleFrame.maxX, legend.convert(legend.bounds, to: view).minX, line: line)
        }

        XCTAssertTrue(title.stringValue.hasPrefix("shippingTotal("))
        assertTitleIsWhole(1280)
        XCTAssertEqual(visibleNames(), [], "The legend gives up its names first")
        XCTAssertEqual(legend.descendants(of: LegendSwatch.self).filter { !$0.isHiddenOrHasHiddenAncestor }.count, 4)
        XCTAssertGreaterThan(legend.frame.width, 0)

        window.setContentSize(NSSize(width: 1800, height: 820))
        window.layoutIfNeeded()
        assertTitleIsWhole(1800)
        XCTAssertEqual(visibleNames(), ["Added", "Removed", "Modified", "Affected"])

        window.setContentSize(NSSize(width: 1000, height: 820))
        window.layoutIfNeeded()
        XCTAssertLessThan(title.frame.width, title.intrinsicContentSize.width, "Only now does the title truncate")
        for swatch in legend.descendants(of: LegendSwatch.self) {
            XCTAssertTrue(legend.bounds.contains(swatch.convert(swatch.bounds, to: legend)), "\(swatch.state)")
        }
    }

    // MARK: Fixture

    private func makeView(appearance: NSAppearance.Name) throws -> FlowGraphView {
        let ids = DeltaState.allCases.map(\.rawValue) + ["guess", "untested", "summary", "long", "join"]
        var graph = makeGraph(ids: ids)
        graph = ControlFlowGraph(
            entityID: graph.entityID,
            nodes: graph.nodes.map { node in
                switch node.id.rawValue {
                case "added": relabel(node, "guard !items.isEmpty")
                case "guess": relabel(node, "if item.requiresTax")
                case "long": relabel(node, Array(repeating: "total += item.price", count: 12).joined(separator: " "))
                case "join":
                    FlowNode(
                        id: node.id,
                        kind: .basicBlock,
                        label: "after for",
                        sourceOrder: node.sourceOrder,
                        synthesis: FlowNodeSynthesis(role: FlowNodeSynthesis.loopExit, ownerSyntaxID: node.id)
                    )
                default: node
                }
            },
            edges: graph.edges,
            entryID: graph.entryID,
            exitID: graph.exitID,
            errorExitID: graph.errorExitID
        )
        var decorations: [StableID: FlowNodeDecoration] = [:]
        for state in DeltaState.allCases {
            decorations[StableID(rawValue: state.rawValue)] = FlowNodeDecoration(state: state)
        }
        decorations[StableID(rawValue: "guess")] = FlowNodeDecoration(
            state: .modified,
            confidence: MatchConfidence(tier: .gumTree, score: 0.55)
        )
        decorations[StableID(rawValue: "untested")] = FlowNodeDecoration(state: .added, coverage: .uncovered)
        decorations[StableID(rawValue: "summary")] = FlowNodeDecoration(state: .retained, summaryCount: 7)
        decorations[StableID(rawValue: "join")] = FlowNodeDecoration(
            state: .retained,
            confidence: MatchConfidence(tier: .gumTree, score: 0.5)
        )

        let view = FlowGraphView(frame: CGRect(x: 0, y: 0, width: 600, height: 1600))
        view.appearance = NSAppearance(named: appearance)
        let layout = DominatorAnchoredLayout().layout(
            graph: graph,
            nodeSizes: FlowNodeMetrics.shared.sizes(for: graph)
        )
        view.display(graph: graph, layout: layout, decorations: decorations, edgeStates: [
            graph.edges[0].id: .added
        ])
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func makeGraph(ids: [String]) -> ControlFlowGraph {
        let stableIDs = ids.map(StableID.init(rawValue:))
        let nodes = ids.enumerated().map { offset, id in
            FlowNode(id: stableIDs[offset], kind: .basicBlock, label: "\(id) label", sourceOrder: offset)
        }
        let edges = zip(stableIDs, stableIDs.dropFirst()).map {
            FlowEdge(source: $0.0, target: $0.1, kind: .fallthrough)
        }
        return ControlFlowGraph(
            entityID: StableID(rawValue: "cues"),
            nodes: nodes,
            edges: edges,
            entryID: stableIDs[0],
            exitID: stableIDs[stableIDs.count - 1],
            errorExitID: stableIDs[stableIDs.count - 1]
        )
    }

    private func relabel(_ node: FlowNode, _ label: String) -> FlowNode {
        FlowNode(id: node.id, kind: node.kind, label: label, sourceOrder: node.sourceOrder)
    }

    /// The median lengths, in points, of the drawn and the bare runs along a straight edge of a node's outline, as
    /// rendered with its dash pattern and line caps.
    private func strokeRuns(of nodeView: FlowNodeView) throws -> (on: CGFloat, off: CGFloat) {
        let scale: CGFloat = 4
        let margin: CGFloat = 4
        let width = Int((nodeView.bounds.width + 2 * margin) * scale)
        let height = Int((nodeView.bounds.height + 2 * margin) * scale)
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: margin, y: margin)
        nodeView.outlineLayer.render(in: context)
        let pixels = try XCTUnwrap(context.data).bindMemory(to: UInt8.self, capacity: width * height * 4)
        // One straight edge of the outline lies `margin` points inside the bitmap, whichever way rows run.
        let row = Int(margin * scale)
        let inset = Int((margin + nodeView.cornerRadius + 2) * scale)
        var runs: [(isOn: Bool, length: Int)] = []
        for column in inset ..< width - inset {
            let isOn = pixels[(row * width + column) * 4 + 3] >= 128
            if runs.last?.isOn == isOn {
                runs[runs.count - 1].length += 1
            } else {
                runs.append((isOn, 1))
            }
        }
        let whole = runs.dropFirst().dropLast()
        func median(_ isOn: Bool) throws -> CGFloat {
            let lengths = whole.filter { $0.isOn == isOn }.map(\.length).sorted()
            XCTAssertFalse(lengths.isEmpty, "No \(isOn ? "drawn" : "bare") runs in \(runs)")
            return CGFloat(lengths.isEmpty ? 0 : lengths[lengths.count / 2]) / scale
        }
        return try (median(true), median(false))
    }

    private func node(_ id: String, in view: FlowGraphView) throws -> FlowNodeView {
        try XCTUnwrap(view.nodeView(withStableID: id), id)
    }

    private func assertColor(
        _ color: CGColor?,
        _ expected: NSColor,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let actual = color.flatMap { NSColor(cgColor: $0)?.usingColorSpace(.sRGB) }
        let wanted = expected.usingColorSpace(.sRGB)
        XCTAssertNotNil(actual, message, file: file, line: line)
        for (left, right) in zip(
            [actual?.redComponent, actual?.greenComponent, actual?.blueComponent],
            [wanted?.redComponent, wanted?.greenComponent, wanted?.blueComponent]
        ) {
            XCTAssertEqual(left ?? -1, right ?? -2, accuracy: 0.002, message, file: file, line: line)
        }
    }
}
