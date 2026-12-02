import FlowDeltaCore

/// The decisions of one graph that decide whether a loop runs, or runs again.
struct LoopDecisions {
    private let analysis: FlowGraphAnalysis?
    private let headers: Set<StableID>

    /// The loop headers of `analysis`: the entries of its recorded `loop` regions (so a loop whose body always
    /// leaves still has one) and the headers its loop forest finds.
    init(analysis: FlowGraphAnalysis?, regions: [FlowRegion]) {
        self.analysis = analysis
        headers = Set(regions.filter { $0.kind == .loop }.map(\.entryID))
            .union(analysis?.loops.loops.map(\.header) ?? [])
    }

    /// Whether the node is a loop decision: a loop header that is a decision, or a decision whose back edge returns
    /// to a header that is not one, as a `repeat`-`while` condition does. A trailing `if` whose false exit the
    /// builder made a `loopBack` returns to a header that is itself a decision, so it is not one.
    func contains(_ node: FlowNode) -> Bool {
        guard let analysis, ControlCausality.isDecision(node) else { return false }
        if headers.contains(node.id) {
            return true
        }
        return analysis.index.outgoing(from: node.id).contains { edge in
            analysis.loops.backEdgeIDs.contains(edge.id) && headers.contains(edge.target)
                && analysis.index.node(id: edge.target).map(ControlCausality.isDecision) == false
        }
    }

    func containsNode(id: StableID) -> Bool {
        analysis?.index.node(id: id).map(contains) == true
    }
}

/// Where the decisions of one graph sit, in node delta IDs, so a decision can be matched with one in the other graph.
struct DecisionPlaces {
    /// A decision's kind, the region around it and the statements next to it.
    struct Place {
        /// The node kind and the label's leading keyword, such as `if` or `for`.
        let kind: String
        /// The node delta of the entry of the innermost region that contains the decision without being entered
        /// through it, or nil at the top level.
        let enclosing: StableID?
        /// The node deltas of the decision's predecessors and of the statement its own region continues to.
        let anchors: Set<String>

        func matches(_ other: Place) -> Bool {
            kind == other.kind && enclosing == other.enclosing && !anchors.isDisjoint(with: other.anchors)
        }
    }

    private let analysis: FlowGraphAnalysis
    private let nesting: RegionNesting
    private let deltaID: (StableID) -> StableID

    init(analysis: FlowGraphAnalysis, regions: [FlowRegion], deltaID: @escaping (StableID) -> StableID) {
        self.analysis = analysis
        nesting = RegionNesting(regions)
        self.deltaID = deltaID
    }

    func place(of node: FlowNode) -> Place {
        let keyword = node.label.split { !($0.isLetter || $0 == "_") }.first.map(String.init) ?? ""
        var anchors = Set(analysis.index.predecessors(of: node.id).map { "before \(deltaID($0).rawValue)" })
        if let continuation = nesting.entered(through: node.id)?.continuationID {
            anchors.insert("after \(deltaID(continuation).rawValue)")
        }
        return Place(
            kind: "\(node.kind.rawValue) \(keyword)",
            enclosing: nesting.enclosing(node.id).map { deltaID($0.entryID) },
            anchors: anchors
        )
    }
}
