import AppKit
import FlowDeltaCore
import FlowDeltaLayout
import QuartzCore

/// A key the graph forwards to its delegate once it has handled navigation itself.
@MainActor
@objc(FDFlowGraphKeyCommand)
public enum FlowGraphKeyCommand: Int {
    /// Return or Enter.
    case activate
    /// Space.
    case toggleSlice
    /// Escape.
    case cancel
}

@MainActor
@objc public protocol FlowGraphViewDelegate: AnyObject {
    func flowGraphView(_ view: FlowGraphView, didSelectNodeWithStableID stableID: String)
    /// The context menu for a node. The node is selected before this is asked.
    @objc optional func flowGraphView(_ view: FlowGraphView, menuForNodeWithStableID stableID: String) -> NSMenu?
    /// Handles Return, Space or Escape in the focused graph; false lets the key continue up the responder chain.
    @objc optional func flowGraphView(_ view: FlowGraphView, perform command: FlowGraphKeyCommand) -> Bool
}

@MainActor
@objc(FDFlowGraphView)
public final class FlowGraphView: NSView {
    private let canvasLayer = CALayer()
    private var edgeContainer = CALayer()
    private var nodeViews: [StableID: FlowNodeView] = [:]
    private var activeNodeIDs: Set<StableID> = []
    private var pendingRemoval: [StableID: UUID] = [:]
    private var currentLayout: GraphLayoutResult?
    /// A node to reveal once the view has a visible size.
    private var pendingRevealID: String?
    private var nodeDecorations: [StableID: FlowNodeDecoration] = [:]
    private var edgeStates: [StableID: DeltaState] = [:]
    private var selectedNode: StableID?
    private var emphasizedNodes: Set<StableID>?
    var scheduleAnimationCleanup: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { duration, cleanup in
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { cleanup() }
    }

    public weak var delegate: (any FlowGraphViewDelegate)?

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureLayerTree()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayerTree()
    }

    override public var isFlipped: Bool {
        true
    }

    public var renderedNodeCount: Int {
        nodeViews.count
    }

    public var renderedStableIDs: [String] {
        nodeViews.keys.map(\.rawValue).sorted()
    }

    public var renderedEdgeCount: Int {
        edgeContainer.sublayers?.count ?? 0
    }

    public func display(
        graph: ControlFlowGraph,
        layout: GraphLayoutResult,
        nodeStates: [StableID: DeltaState] = [:],
        edgeStates: [StableID: DeltaState] = [:],
        animated: Bool = false,
        duration: TimeInterval = 0.6
    ) {
        display(
            graph: graph,
            layout: layout,
            decorations: nodeStates.mapValues { FlowNodeDecoration(state: $0) },
            edgeStates: edgeStates,
            animated: animated,
            duration: duration
        )
    }

    /// Draws `graph` at `layout`, each node with its decoration. A node without one is drawn by its kind.
    public func display(
        graph: ControlFlowGraph,
        layout: GraphLayoutResult,
        decorations: [StableID: FlowNodeDecoration],
        edgeStates: [StableID: DeltaState] = [:],
        animated: Bool = false,
        duration: TimeInterval = 0.6
    ) {
        nodeDecorations = decorations
        self.edgeStates = edgeStates
        let previousLayout = currentLayout
        let previousEdges = edgeContainer
        var nextEdges = CALayer()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            nextEdges = makeEdgeContainer(graph: graph, layout: layout)
        }
        canvasLayer.insertSublayer(nextEdges, at: 0)
        edgeContainer = nextEdges

        let nextIDs = Set(graph.nodes.map(\.id))
        let outgoingIDs = activeNodeIDs.subtracting(nextIDs)
        activeNodeIDs = nextIDs
        if let selectedNode, !nextIDs.contains(selectedNode) {
            self.selectedNode = nil
            noteFocusRingMaskChanged()
        }
        for node in graph.nodes {
            pendingRemoval.removeValue(forKey: node.id)
            let nodeView = nodeViews[node.id] ?? makeNodeView(node)
            update(nodeView, for: node, decoration: nodeDecorations[node.id])
            if nodeView.superview == nil {
                addSubview(nodeView)
            }
            nodeViews[node.id] = nodeView
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (id, nodeView) in nodeViews {
            guard let frame = layout.nodeFrames[id] else { continue }
            nodeView.frame = frame
            nodeView.shapeLayer.opacity = 1
            nodeView.shapeLayer.path = CGPath(
                roundedRect: nodeView.bounds,
                cornerWidth: 9,
                cornerHeight: 9,
                transform: nil
            )
            nodeView.updateTextGeometry()
        }
        CATransaction.commit()

        if animated, let previousLayout {
            animateNodes(
                from: previousLayout.nodeFrames,
                to: layout.nodeFrames,
                duration: duration
            )
            animateEdges(from: previousEdges, to: nextEdges, duration: duration)
            scheduleCleanup(duration: duration, outgoingIDs: outgoingIDs, previousEdges: previousEdges)
        } else {
            previousEdges.removeFromSuperlayer()
            pendingRemoval.removeAll()
            for id in Set(nodeViews.keys).subtracting(nextIDs) {
                nodeViews.removeValue(forKey: id)?.removeFromSuperview()
            }
        }

        currentLayout = layout
        canvasLayer.frame = CGRect(origin: .zero, size: layout.contentSize)
        nextEdges.frame = canvasLayer.bounds
        frame.size = layout.contentSize
        needsLayout = true
        updateNodeEmphasis()
    }

    private func scheduleCleanup(duration: TimeInterval, outgoingIDs: Set<StableID>, previousEdges: CALayer) {
        let transition = UUID()
        for id in outgoingIDs {
            pendingRemoval[id] = transition
        }
        scheduleAnimationCleanup(duration) { [weak self] in
            previousEdges.removeFromSuperlayer()
            guard let self else { return }
            for id in outgoingIDs where pendingRemoval[id] == transition {
                pendingRemoval.removeValue(forKey: id)
                nodeViews.removeValue(forKey: id)?.removeFromSuperview()
            }
        }
    }

    public func hasActiveNodeAnimations() -> Bool {
        nodeViews.values.contains { $0.shapeLayer.animationKeys()?.isEmpty == false }
    }

    public var selectedStableID: String? {
        selectedNode?.rawValue
    }

    public var emphasizedStableIDs: Set<String>? {
        emphasizedNodes.map { Set($0.map(\.rawValue)) }
    }

    /// The context menu the delegate supplies for a node, or nil when it supplies none.
    public func menuForNode(withStableID stableID: String) -> NSMenu? {
        delegate?.flowGraphView?(self, menuForNodeWithStableID: stableID)
    }

    public func selectNode(withStableID stableID: String?) {
        let id = stableID.map(StableID.init(rawValue:))
        selectedNode = id.flatMap { activeNodeIDs.contains($0) ? $0 : nil }
        updateNodeEmphasis()
        noteFocusRingMaskChanged()
    }

    func containsNode(withStableID stableID: String) -> Bool {
        activeNodeIDs.contains(StableID(rawValue: stableID))
    }

    /// Selects a node as a click or a key would, and tells the delegate.
    private func choose(_ id: StableID, takeFocus: Bool = false) {
        guard activeNodeIDs.contains(id) else { return }
        selectedNode = id
        updateNodeEmphasis()
        noteFocusRingMaskChanged()
        if takeFocus {
            window?.makeFirstResponder(self)
        }
        delegate?.flowGraphView(self, didSelectNodeWithStableID: id.rawValue)
    }

    public func emphasizeNodes(withStableIDs stableIDs: Set<String>?) {
        emphasizedNodes = stableIDs.map { Set($0.map(StableID.init(rawValue:))) }
        updateNodeEmphasis()
    }

    private func configureLayerTree() {
        wantsLayer = true
        layer = canvasLayer
        updateCanvasColor()
        canvasLayer.addSublayer(edgeContainer)
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateCanvasColor()
        updateNodeEmphasis()
    }

    /// Layer colors are resolved once, so they are resolved for this view's appearance rather than the app's.
    private func updateCanvasColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            canvasLayer.backgroundColor = NSColor.windowBackgroundColor.cgColor
        }
    }

    private func makeNodeView(_ node: FlowNode) -> FlowNodeView {
        let nodeView = FlowNodeView(stableID: node.id)
        nodeView.onSelect = { [weak self] id, clicked in
            self?.choose(id, takeFocus: clicked)
        }
        nodeView.menuProvider = { [weak self] id in
            guard let self, activeNodeIDs.contains(id) else { return nil }
            return menuForNode(withStableID: id.rawValue)
        }
        update(nodeView, for: node, decoration: nodeDecorations[node.id])
        return nodeView
    }

    private func update(_ nodeView: FlowNodeView, for node: FlowNode, decoration: FlowNodeDecoration?) {
        let state = decoration?.state
        let fill = switch state {
        case .added:
            NSColor(calibratedRed: 0.79, green: 0.91, blue: 0.75, alpha: 1)
        case .removed:
            NSColor(calibratedRed: 0.95, green: 0.77, blue: 0.72, alpha: 1)
        case .modified:
            NSColor(calibratedRed: 0.97, green: 0.88, blue: 0.57, alpha: 1)
        case .affected:
            NSColor(calibratedRed: 0.84, green: 0.78, blue: 0.93, alpha: 1)
        case .retained:
            NSColor(calibratedRed: 0.83, green: 0.89, blue: 0.95, alpha: 1)
        case nil:
            switch node.kind {
            case .entry:
                NSColor(calibratedRed: 0.82, green: 0.91, blue: 0.78, alpha: 1)
            case .exit, .errorExit:
                NSColor(calibratedRed: 0.94, green: 0.82, blue: 0.78, alpha: 1)
            case .condition, .switchCase:
                NSColor(calibratedRed: 0.98, green: 0.91, blue: 0.66, alpha: 1)
            case .deferBlock, .catchBlock:
                NSColor(calibratedRed: 0.86, green: 0.82, blue: 0.94, alpha: 1)
            case .basicBlock:
                NSColor(calibratedRed: 0.83, green: 0.89, blue: 0.95, alpha: 1)
            }
        }
        nodeView.shapeLayer.fillColor = fill.cgColor
        nodeView.shapeLayer.strokeColor = NSColor(calibratedWhite: 0.35, alpha: 0.8).cgColor
        nodeView.labelLayer.string = node.label
        nodeView.setAccessibilityLabel(node.label.replacingOccurrences(of: "\n", with: ", "))
        nodeView.setAccessibilityHelp(state.map { "Flow node state: \($0.rawValue)" } ?? "Control-flow node")
    }

    private func makeEdgeContainer(graph: ControlFlowGraph, layout: GraphLayoutResult) -> CALayer {
        let container = CALayer()
        for edge in graph.edges {
            guard let route = layout.edgeRoutes[edge.id], let first = route.points.first else { continue }
            let path = CGMutablePath()
            path.move(to: first)
            for point in route.points.dropFirst() {
                path.addLine(to: point)
            }
            let layer = CAShapeLayer()
            layer.name = "edge:\(edge.id.rawValue)"
            layer.path = path
            layer.fillColor = nil
            let state = edgeStates[edge.id]
            if edge.kind == .dataDependency {
                layer.lineDashPattern = [2, 3]
            }
            switch state {
            case .added:
                layer.strokeColor = NSColor.systemGreen.cgColor
            case .removed:
                layer.strokeColor = NSColor.systemRed.cgColor
                layer.lineDashPattern = [5, 3]
            case .modified:
                layer.strokeColor = NSColor.systemOrange.cgColor
            case .affected:
                layer.strokeColor = NSColor.systemPurple.cgColor
            case .retained, nil:
                layer.strokeColor = edge.kind == .dataDependency
                    ? NSColor.systemTeal.cgColor
                    : route.isBackEdge
                    ? NSColor.systemOrange.cgColor
                    : NSColor(calibratedWhite: 0.35, alpha: 0.75).cgColor
            }
            layer.lineWidth = route.isBackEdge ? 2 : 1.5
            layer.lineJoin = .round
            layer.lineCap = .round
            container.addSublayer(layer)
        }
        return container
    }

    private func animateNodes(
        from oldFrames: [StableID: CGRect],
        to newFrames: [StableID: CGRect],
        duration: TimeInterval
    ) {
        let transition = StagedLayoutTransition(oldFrames: oldFrames, newFrames: newFrames)
        let progresses: [CGFloat] = [0, 0.25, 0.75, 1]
        for (id, nodeView) in nodeViews {
            let states = progresses.compactMap { progress in
                transition.states(at: progress).first { $0.id == id }
            }
            guard states.count == progresses.count else { continue }
            let position = CAKeyframeAnimation(keyPath: "position")
            position.keyTimes = [0, 0.25, 0.75, 1]
            position.values = states.map { NSValue(point: $0.frame.center) }
            let bounds = CAKeyframeAnimation(keyPath: "bounds")
            bounds.keyTimes = position.keyTimes
            bounds.values = states.map { NSValue(rect: CGRect(origin: .zero, size: $0.frame.size)) }
            let opacity = CAKeyframeAnimation(keyPath: "opacity")
            opacity.keyTimes = position.keyTimes
            opacity.values = states.map(\.opacity)
            let group = CAAnimationGroup()
            group.animations = [position, bounds, opacity]
            group.duration = duration
            group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            nodeView.shapeLayer.add(group, forKey: "flowdelta.stagedTransition")
        }
    }

    private func animateEdges(from old: CALayer, to new: CALayer, duration: TimeInterval) {
        let fadeOut = CAKeyframeAnimation(keyPath: "opacity")
        fadeOut.keyTimes = [0, 0.25, 1]
        fadeOut.values = [1, 0, 0]
        fadeOut.duration = duration
        old.add(fadeOut, forKey: "flowdelta.fadeRemovedEdges")

        let fadeIn = CAKeyframeAnimation(keyPath: "opacity")
        fadeIn.keyTimes = [0, 0.75, 1]
        fadeIn.values = [0, 0, 1]
        fadeIn.duration = duration
        new.add(fadeIn, forKey: "flowdelta.revealAddedEdges")
    }

    private func updateNodeEmphasis() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for (id, nodeView) in nodeViews {
                let layer = nodeView.shapeLayer
                let isSelected = id == selectedNode
                layer.lineWidth = isSelected ? 3 : 1
                layer.strokeColor = isSelected
                    ? NSColor.keyboardFocusIndicatorColor.cgColor
                    : NSColor(calibratedWhite: 0.35, alpha: 0.8).cgColor
                layer.opacity = emphasizedNodes.map { $0.contains(id) ? 1 : 0.20 } ?? 1
            }
        }
        CATransaction.commit()
    }
}

@MainActor
private final class FlowNodeView: NSView {
    let stableID: StableID
    let shapeLayer = CAShapeLayer()
    let labelLayer = CATextLayer()
    var onSelect: ((StableID, Bool) -> Void)?
    var menuProvider: ((StableID) -> NSMenu?)?

    init(stableID: StableID) {
        self.stableID = stableID
        super.init(frame: .zero)
        wantsLayer = true
        layer = shapeLayer
        shapeLayer.name = "node:\(stableID.rawValue)"
        shapeLayer.lineWidth = 1
        shapeLayer.shadowColor = NSColor.black.cgColor
        shapeLayer.shadowOpacity = 0.16
        shapeLayer.shadowRadius = 3
        shapeLayer.shadowOffset = CGSize(width: 0, height: 1)
        labelLayer.name = "label"
        labelLayer.alignmentMode = .center
        labelLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        labelLayer.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        labelLayer.fontSize = 12
        // Node fills are fixed light colors, so their labels are a fixed dark color in every appearance.
        labelLayer.foregroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
        labelLayer.isWrapped = true
        shapeLayer.addSublayer(labelLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier(stableID.rawValue)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var isFlipped: Bool {
        true
    }

    override func layout() {
        super.layout()
        shapeLayer.path = CGPath(
            roundedRect: bounds,
            cornerWidth: 9,
            cornerHeight: 9,
            transform: nil
        )
        updateTextGeometry()
    }

    override func mouseDown(with event: NSEvent) {
        onSelect?(stableID, true)
    }

    override func accessibilityPerformPress() -> Bool {
        onSelect?(stableID, false)
        return true
    }

    /// Like Finder, a secondary click selects the node before showing its menu.
    override func menu(for event: NSEvent) -> NSMenu? {
        onSelect?(stableID, false)
        return menuProvider?(stableID)
    }

    override func accessibilityPerformShowMenu() -> Bool {
        onSelect?(stableID, false)
        guard let menu = menuProvider?(stableID) else { return false }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY), in: self)
        return true
    }

    func updateTextGeometry() {
        labelLayer.frame = bounds.insetBy(dx: 9, dy: 9)
    }
}

// MARK: Keyboard

public extension FlowGraphView {
    /// Replays a reveal requested before the enclosing clip view had a size.
    override func resize(withOldSuperviewSize oldSize: NSSize) {
        super.resize(withOldSuperviewSize: oldSize)
        if let pendingRevealID {
            revealNode(withStableID: pendingRevealID)
        }
    }

    /// Scrolls so a node is centered horizontally and near the top, as when a function is first shown. Before the view
    /// has a visible size, the reveal waits for its next layout.
    func revealNode(withStableID stableID: String) {
        guard let frame = currentLayout?.nodeFrames[StableID(rawValue: stableID)] else { return }
        let visible = visibleRect
        guard visible.width > 0, visible.height > 0 else {
            pendingRevealID = stableID
            return
        }
        pendingRevealID = nil
        let origin = CGPoint(x: frame.midX - visible.width / 2, y: frame.minY - 24)
        scrollToVisible(CGRect(origin: origin, size: visible.size))
    }

    /// Scrolls a node into view, with a margin so its neighbors show too.
    func scrollNode(withStableIDToVisible stableID: String) {
        guard let frame = currentLayout?.nodeFrames[StableID(rawValue: stableID)] else { return }
        scrollToVisible(frame.insetBy(dx: -24, dy: -24))
    }

    /// Moves the selection as an arrow, Home or End key would, scrolling the new node into view.
    func moveSelection(_ move: GraphNavigationMove) {
        guard let currentLayout,
              let target = GraphNavigator(layout: currentLayout).target(from: selectedNode, move: move)
        else { return }
        if target != selectedNode {
            choose(target)
        }
        if let frame = currentLayout.nodeFrames[target] {
            scrollToVisible(frame.insetBy(dx: -24, dy: -24))
        }
        if let nodeView = nodeViews[target] {
            NSAccessibility.post(element: nodeView, notification: .focusedUIElementChanged)
        }
    }
}

public extension FlowGraphView {
    override var acceptsFirstResponder: Bool {
        true
    }

    override var canBecomeKeyView: Bool {
        !nodeViews.isEmpty
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        // A selection whose node left the graph counts as none.
        if selectedNode.flatMap({ currentLayout?.nodeFrames[$0] }) == nil {
            moveSelection(.first)
        }
        noteFocusRingMaskChanged()
        return true
    }

    override func resignFirstResponder() -> Bool {
        noteFocusRingMaskChanged()
        return super.resignFirstResponder()
    }

    /// The focus ring surrounds the selected node, like a focused icon in Finder.
    override var focusRingMaskBounds: NSRect {
        selectedNode.flatMap { currentLayout?.nodeFrames[$0] } ?? bounds
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 9, yRadius: 9).fill()
    }

    override func keyDown(with event: NSEvent) {
        if let move = Self.move(for: event) {
            moveSelection(move)
        } else if let command = Self.command(for: event), delegate?.flowGraphView?(self, perform: command) == true {
            return
        } else {
            super.keyDown(with: event)
        }
    }

    internal static func move(for event: NSEvent) -> GraphNavigationMove? {
        switch event.specialKey {
        case .upArrow: .up
        case .downArrow: .down
        case .leftArrow: .left
        case .rightArrow: .right
        case .home: .first
        case .end: .last
        default: nil
        }
    }

    internal static func command(for event: NSEvent) -> FlowGraphKeyCommand? {
        switch event.specialKey {
        case .carriageReturn, .enter, .newline: return .activate
        default: break
        }
        switch event.charactersIgnoringModifiers {
        case " ": return .toggleSlice
        case "\u{1b}": return .cancel
        default: return nil
        }
    }
}

private extension CGRect {
    var center: CGPoint {
        CGPoint(x: midX, y: midY)
    }
}
