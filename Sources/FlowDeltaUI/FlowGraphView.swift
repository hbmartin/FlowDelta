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
    /// The short dashes of a data-dependency edge, drawn with round caps.
    static let dataDependencyDashPattern: [NSNumber] = [2, 3]
    /// The dashes of a removed edge, drawn with round caps.
    static let removedEdgeDashPattern: [NSNumber] = [5, 3]
    /// The width of every edge but a back edge.
    static let edgeLineWidth: CGFloat = 1.5
    /// The opacity of an edge outside the emphasized ones. Nodes outside them are drawn dimmed but opaque.
    static let dimmedOpacity: Float = 0.20
    /// The key of the animation that moves a node through an animated display.
    static let transitionAnimationKey = "flowdelta.stagedTransition"
    private let canvasLayer = CALayer()
    private var edgeContainer = CALayer()
    private(set) var nodeViews: [StableID: FlowNodeView] = [:]
    private(set) var activeNodeIDs: Set<StableID> = []
    private var pendingRemoval: [StableID: UUID] = [:]
    /// Edge layers replaced by an animated display and still fading out.
    private var fadingEdges: [CALayer] = []
    private(set) var currentLayout: GraphLayoutResult?
    private(set) var currentGraph: ControlFlowGraph?
    private enum Reveal {
        case start(entry: StableID, keeping: StableID?)
        case center(StableID)
    }

    /// A reveal to replay as the clip view takes its size.
    private var pendingReveal: Reveal?
    private var revealGeneration = 0
    private(set) var nodeDecorations: [StableID: FlowNodeDecoration] = [:]
    private var edgeStates: [StableID: DeltaState] = [:]
    private var selectedNode: StableID?
    private var emphasizedNodes: Set<StableID>?
    private var emphasizedEdges: Set<StableID>?
    /// How many graphs the view has displayed. Each display adds one.
    private(set) var displayCount = 0
    /// Whether the graph has keyboard focus. In the key window, the system focus ring then marks the selected node.
    private var hasKeyboardFocus = false
    /// What assistive apps read: region groups, reading order and rotors.
    let accessibilityModel = FlowGraphAccessibilityModel()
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
        displayCount += 1
        nodeDecorations = decorations
        self.edgeStates = edgeStates
        let previousLayout = currentLayout
        let previousEdges = edgeContainer
        currentGraph = graph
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
        // Each node takes its frame before its style, so its label is laid out once, at its new size.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let palette = FlowPalette.resolved(for: effectiveAppearance)
            for node in graph.nodes {
                pendingRemoval.removeValue(forKey: node.id)
                let nodeView = nodeViews[node.id] ?? makeNodeView(node)
                if let frame = layout.nodeFrames[node.id] {
                    nodeView.frame = frame
                    nodeView.rootLayer.opacity = 1
                }
                nodeView.configure(node: node, decoration: nodeDecorations[node.id], palette: palette)
                if nodeView.superview == nil {
                    addSubview(nodeView)
                }
                nodeViews[node.id] = nodeView
            }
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
            // A display without animation ends every transition still running, so nothing moves or fades after it.
            for edges in fadingEdges + [previousEdges] {
                edges.removeFromSuperlayer()
            }
            fadingEdges = []
            pendingRemoval.removeAll()
            for id in Set(nodeViews.keys).subtracting(nextIDs) {
                nodeViews.removeValue(forKey: id)?.removeFromSuperview()
            }
            for nodeView in nodeViews.values {
                nodeView.rootLayer.removeAnimation(forKey: Self.transitionAnimationKey)
            }
        }

        currentLayout = layout
        accessibilityModel.graphDidChange()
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
        fadingEdges.append(previousEdges)
        scheduleAnimationCleanup(duration) { [weak self] in
            previousEdges.removeFromSuperlayer()
            guard let self else { return }
            fadingEdges.removeAll { $0 === previousEdges }
            for id in outgoingIDs where pendingRemoval[id] == transition {
                pendingRemoval.removeValue(forKey: id)
                nodeViews.removeValue(forKey: id)?.removeFromSuperview()
            }
        }
    }

    public func hasActiveNodeAnimations() -> Bool {
        nodeViews.values.contains { $0.rootLayer.animationKeys()?.isEmpty == false }
    }

    /// The view drawing a node, if the graph shows it.
    func nodeView(withStableID stableID: String) -> FlowNodeView? {
        nodeViews[StableID(rawValue: stableID)]
    }

    /// Each edge layer's opacity, by layer name.
    var edgeOpacities: [String: Float] {
        Dictionary(uniqueKeysWithValues: (edgeContainer.sublayers ?? []).compactMap { layer in
            layer.name.map { ($0, layer.opacity) }
        })
    }

    /// Each edge layer's stroke color, by layer name.
    var edgeStrokeColors: [String: CGColor] {
        Dictionary(uniqueKeysWithValues: (edgeContainer.sublayers ?? []).compactMap { layer in
            guard let shape = layer as? CAShapeLayer, let name = shape.name, let color = shape.strokeColor else {
                return nil
            }
            return (name, color)
        })
    }

    public var selectedStableID: String? {
        selectedNode?.rawValue
    }

    public var emphasizedStableIDs: Set<String>? {
        emphasizedNodes.map { Set($0.map(\.rawValue)) }
    }

    /// The edges drawn at full strength while the rest are dimmed, or nil when every edge is.
    public var emphasizedEdgeStableIDs: Set<String>? {
        emphasizedEdges.map { Set($0.map(\.rawValue)) }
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
    func choose(_ id: StableID, takeFocus: Bool = false) {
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

    /// Dims every edge but those with `stableIDs`, as `emphasizeNodes(withStableIDs:)` dims nodes; nil draws every
    /// edge at full strength. The choice holds across `display` calls.
    public func emphasizeEdges(withStableIDs stableIDs: Set<String>?) {
        emphasizedEdges = stableIDs.map { Set($0.map(StableID.init(rawValue:))) }
        updateNodeEmphasis()
    }

    private func configureLayerTree() {
        wantsLayer = true
        layer = canvasLayer
        updateCanvasColor()
        canvasLayer.addSublayer(edgeContainer)
        configureAccessibility()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateCanvasColor()
        recolor()
        updateNodeEmphasis()
    }

    /// Redraws nodes and edges in the palette of the view's new appearance.
    private func recolor() {
        guard let graph = currentGraph else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let palette = FlowPalette.resolved(for: effectiveAppearance)
            for node in graph.nodes {
                nodeViews[node.id]?.configure(node: node, decoration: nodeDecorations[node.id], palette: palette)
            }
            guard let currentLayout else { return }
            let edges = makeEdgeContainer(graph: graph, layout: currentLayout)
            edges.frame = canvasLayer.bounds
            canvasLayer.replaceSublayer(edgeContainer, with: edges)
            edgeContainer = edges
        }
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
        nodeView.onAccessibilityFocus = { [weak self] id in
            self?.accessibilityDidFocusNode(id)
        }
        nodeView.menuProvider = { [weak self] id in
            guard let self, activeNodeIDs.contains(id) else { return nil }
            return menuForNode(withStableID: id.rawValue)
        }
        return nodeView
    }

    private func makeEdgeContainer(graph: ControlFlowGraph, layout: GraphLayoutResult) -> CALayer {
        let palette = FlowPalette.resolved(for: effectiveAppearance)
        let container = CALayer()
        for edge in graph.edges {
            guard let route = layout.edgeRoutes[edge.id], let first = route.points.first else { continue }
            let path = CGMutablePath()
            path.move(to: first)
            for point in route.points.dropFirst() {
                path.addLine(to: point)
            }
            let layer = CAShapeLayer()
            layer.name = Self.edgeLayerName(edge.id)
            layer.path = path
            layer.fillColor = nil
            let state = edgeStates[edge.id]
            if edge.kind == .dataDependency {
                layer.lineDashPattern = Self.dataDependencyDashPattern
            }
            if state == .removed {
                layer.lineDashPattern = Self.removedEdgeDashPattern
            }
            layer.strokeColor = palette.edge(for: state, kind: edge.kind, isBackEdge: route.isBackEdge).cgColor
            layer.lineWidth = route.isBackEdge ? 2 : Self.edgeLineWidth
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
            nodeView.rootLayer.add(group, forKey: Self.transitionAnimationKey)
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

    /// Whether AppKit draws the focus ring: around the selected node while the graph has focus in the key window.
    private var drawsFocusRing: Bool {
        hasKeyboardFocus && focusRingType != .none && window?.isKeyWindow == true
    }

    private func updateNodeEmphasis() {
        let drawsFocusRing = drawsFocusRing
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (id, nodeView) in nodeViews {
            nodeView.isSelected = id == selectedNode
            // The focus ring and the node's own ring would show as two rings, so the focus ring replaces it.
            nodeView.showsFocusRing = drawsFocusRing && id == selectedNode
            nodeView.isDimmed = emphasizedNodes.map { !$0.contains(id) } ?? false
        }
        let dimmedEdgeNames = emphasizedEdges.map { emphasized in
            Set((currentGraph?.edges ?? []).filter { !emphasized.contains($0.id) }.map { Self.edgeLayerName($0.id) })
        } ?? []
        for layer in edgeContainer.sublayers ?? [] {
            layer.opacity = layer.name.map(dimmedEdgeNames.contains) == true ? Self.dimmedOpacity : 1
        }
        CATransaction.commit()
    }

    static func edgeLayerName(_ id: StableID) -> String {
        "edge:\(id.rawValue)"
    }
}

// MARK: Keyboard

public extension FlowGraphView {
    /// Replays a reveal while the enclosing clip view takes its size.
    override func resize(withOldSuperviewSize oldSize: NSSize) {
        super.resize(withOldSuperviewSize: oldSize)
        switch pendingReveal {
        case let .start(entry, keeping): revealStart(entry: entry, keeping: keeping)
        case let .center(id): revealNode(withStableID: id.rawValue)
        case nil: break
        }
    }

    /// Scrolls so the node is centered horizontally and near the top. A reveal requested before the graph has
    /// a visible size waits for the clip view's next layout.
    func revealNode(withStableID stableID: String) {
        let id = StableID(rawValue: stableID)
        guard let frame = currentLayout?.nodeFrames[id] else { return }
        revealGeneration += 1
        let visible = visibleRect
        guard visible.width > 0, visible.height > 0 else {
            pendingReveal = .center(id)
            return
        }
        pendingReveal = nil
        let origin = CGPoint(x: frame.midX - visible.width / 2, y: frame.minY - 24)
        scrollToVisible(CGRect(origin: origin, size: visible.size))
    }

    /// Scrolls as when a function is first shown: the entry node near the top and, while the entry and `keeping`
    /// still show in full that way, the graph's leading edge with the back-edge lanes left of the nodes. Otherwise
    /// the entry is centered horizontally.
    ///
    /// A pane often passes through other sizes in the layout pass that first sizes it, so the reveal waits for a
    /// visible size and then follows each new size until the run loop turns or the graph scrolls to a node.
    func revealStart(entry: StableID, keeping key: StableID?) {
        guard let layout = currentLayout, let entryFrame = layout.nodeFrames[entry] else {
            pendingReveal = nil
            return
        }
        pendingReveal = .start(entry: entry, keeping: key)
        let visible = visibleRect
        guard visible.width > 0, visible.height > 0 else { return }
        revealGeneration += 1
        let generation = revealGeneration
        DispatchQueue.main.async { [weak self] in
            if let self, revealGeneration == generation {
                pendingReveal = nil
            }
        }
        let shown = [entryFrame] + [key.flatMap { layout.nodeFrames[$0] }].compactMap(\.self)
        let fromLeadingEdge = shown.allSatisfy { $0.maxX <= visible.width }
        let originX = fromLeadingEdge ? 0 : entryFrame.midX - visible.width / 2
        scrollToVisible(CGRect(origin: CGPoint(x: originX, y: entryFrame.minY - 24), size: visible.size))
    }

    /// Scrolls a node into view, with a margin so its neighbors show too.
    func scrollNode(withStableIDToVisible stableID: String) {
        guard let frame = currentLayout?.nodeFrames[StableID(rawValue: stableID)] else { return }
        pendingReveal = nil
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
        scrollNode(withStableIDToVisible: target.rawValue)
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
        hasKeyboardFocus = true
        // A selection whose node left the graph counts as none.
        if selectedNode.flatMap({ currentLayout?.nodeFrames[$0] }) == nil {
            moveSelection(.first)
        }
        noteFocusRingMaskChanged()
        updateNodeEmphasis()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        hasKeyboardFocus = false
        noteFocusRingMaskChanged()
        updateNodeEmphasis()
        return true
    }

    /// The focus ring surrounds the selected node, like a focused icon in Finder.
    override var focusRingMaskBounds: NSRect {
        selectedNode.flatMap { currentLayout?.nodeFrames[$0] } ?? bounds
    }

    /// The selected node's own shape, a capsule for a join, or the whole graph when nothing is selected.
    override func drawFocusRingMask() {
        if let nodeView = selectedNode.flatMap({ nodeViews[$0] }) {
            nodeView.outlineInSuperview.fill()
        } else {
            NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 9, yRadius: 9).fill()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.removeObserver(self, name: name, object: window)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowKeyStateDidChange(_:)),
                name: name,
                object: window
            )
        }
        updateNodeEmphasis()
    }

    /// AppKit draws the focus ring only in the key window, so the node's own ring shows while the window is not key.
    @objc private func windowKeyStateDidChange(_: Notification) {
        updateNodeEmphasis()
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
