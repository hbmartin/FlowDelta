import FlowDeltaCore
import Foundation

/// The graph analyses one function delta reads, built once for each side that has a graph.
///
/// `old` and `new` analyze the graphs as built. `oldDependence` and `newDependence`, which control causality reads,
/// also say where an error goes that no `catch` clause matches: a catch dispatch whose clauses do not catch every
/// error gets one more `.catchFlow` edge, labeled `unmatched`, to where such an error goes next (see
/// `UnmatchedErrorEdges`), so the dispatch decides between its handlers and letting the error go on. They are the
/// same analyses when no dispatch needs that edge. The edges exist only in these analyses; graphs, reports and
/// classifications never see them.
struct DeltaGraphAnalyses {
    let old: FlowGraphAnalysis?
    let new: FlowGraphAnalysis?
    let oldDependence: FlowGraphAnalysis?
    let newDependence: FlowGraphAnalysis?

    init(oldGraph: ControlFlowGraph?, newGraph: ControlFlowGraph?) {
        let old = oldGraph.map { FlowGraphAnalysis($0) }
        let new = newGraph.map { FlowGraphAnalysis($0) }
        self.old = old
        self.new = new
        oldDependence = Self.dependence(of: oldGraph, analysis: old)
        newDependence = Self.dependence(of: newGraph, analysis: new)
    }

    /// The old graph's recorded regions, or the hammocks recovered from it when it recorded none. Recovery is
    /// computed on each access, so read this once.
    var oldRegions: [FlowRegion] {
        old?.regions ?? []
    }

    /// The new graph's recorded regions, or the hammocks recovered from it when it recorded none. Recovery is
    /// computed on each access, so read this once.
    var newRegions: [FlowRegion] {
        new?.regions ?? []
    }

    private static func dependence(of graph: ControlFlowGraph?, analysis: FlowGraphAnalysis?) -> FlowGraphAnalysis? {
        guard let graph, let analysis else { return nil }
        let unmatched = UnmatchedErrorEdges.edges(in: graph, analysis: analysis)
        guard !unmatched.isEmpty else { return analysis }
        return FlowGraphAnalysis(ControlFlowGraph(
            entityID: graph.entityID,
            nodes: graph.nodes,
            edges: graph.edges + unmatched,
            entryID: graph.entryID,
            exitID: graph.exitID,
            errorExitID: graph.errorExitID,
            regions: graph.regions
        ))
    }
}

/// Where an error goes that no clause of a catch dispatch matches.
///
/// The builders connect a dispatch only to its clauses, so a dispatch with one clause has one successor and decides
/// nothing. When no clause catches every error, an error no clause matches goes on to the dispatch of the nearest
/// enclosing `do` or `try` whose body (not a handler) holds this one, or to the error exit when there is none. Going
/// through a `finally` clause on the way is left out: it runs either way.
enum UnmatchedErrorEdges {
    static let label = "unmatched"

    /// The `unmatched` edge of each dispatch in `graph` that needs one, in graph order.
    static func edges(in graph: ControlFlowGraph, analysis: FlowGraphAnalysis) -> [FlowEdge] {
        let dispatches = graph.nodes.filter { $0.synthesis?.role == FlowNodeSynthesis.catchDispatch }
        guard !dispatches.isEmpty else { return [] }
        let regions = TryRegions(regions: graph.regions ?? [], dispatches: dispatches)
        return dispatches.compactMap { dispatch in
            let outgoing = analysis.index.outgoing(from: dispatch.id)
            guard !outgoing.isEmpty, outgoing.allSatisfy({ $0.kind == .catchFlow }),
                  !outgoing.contains(where: { analysis.index.node(id: $0.target).map(isCatchAll) ?? true })
            else { return nil }
            let target = regions.outerDispatch(of: dispatch.id, dominators: analysis.dominators) ?? graph.errorExitID
            return FlowEdge(source: dispatch.id, target: target, kind: .catchFlow, label: label)
        }
    }

    /// Whether a `catch` or `except` clause catches every error: a bare `catch` or `except`, a JavaScript or
    /// TypeScript `catch (e)`, a Swift `catch let e` or `catch var e`, or a Python `except Exception` or
    /// `except BaseException` (alone or in a tuple). A clause of any other form, or of a form not known here, is
    /// typed unless it is one of these; an unknown keyword counts as catching everything, so no edge is invented.
    static func isCatchAll(_ clause: FlowNode) -> Bool {
        let label = clause.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if label.hasPrefix("except") {
            return isCatchAllExcept(label.dropFirst("except".count))
        }
        guard label.hasPrefix("catch") else { return true }
        var rest = label.dropFirst("catch".count).trimmingCharacters(in: .whitespaces)
        if rest.hasSuffix("{") {
            rest = rest.dropLast().trimmingCharacters(in: .whitespaces)
        }
        if rest.isEmpty || rest.hasPrefix("(") {
            return true
        }
        let words = rest.split(whereSeparator: \.isWhitespace)
        return words.count == 2 && (words[0] == "let" || words[0] == "var")
            && words[1].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    private static func isCatchAllExcept(_ clause: Substring) -> Bool {
        guard clause.first != "*" else { return false }
        var rest = clause.trimmingCharacters(in: .whitespaces)
        if rest.hasSuffix(":") {
            rest = rest.dropLast().trimmingCharacters(in: .whitespaces)
        }
        guard !rest.isEmpty else { return true }
        let types = rest.components(separatedBy: " as ")[0]
            .trimmingCharacters(in: CharacterSet(charactersIn: "() "))
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return types.contains("Exception") || types.contains("BaseException")
    }
}

/// The `do` and `try` regions of one graph and the catch dispatch each owns.
private struct TryRegions {
    private let nesting: RegionNesting
    private let dispatchByRegion: [StableID: StableID]

    init(regions: [FlowRegion], dispatches: [FlowNode]) {
        nesting = RegionNesting(regions)
        var dispatchByRegion: [StableID: StableID] = [:]
        for dispatch in dispatches {
            if let region = Self.innermostTry(containing: dispatch.id, nesting: nesting) {
                dispatchByRegion[region.id] = dispatchByRegion[region.id] ?? dispatch.id
            }
        }
        self.dispatchByRegion = dispatchByRegion
    }

    /// The dispatch of the nearest enclosing `do` or `try` that holds the dispatch's statement in its body: one that
    /// does not decide whether the statement runs, as it would if the statement sat in one of its handlers.
    func outerDispatch(of dispatch: StableID, dominators: DominatorTree) -> StableID? {
        guard let own = Self.innermostTry(containing: dispatch, nesting: nesting) else { return nil }
        var region = nesting.parent(of: own)
        while let current = region {
            if let outer = dispatchByRegion[current.id], !dominators.dominates(outer, own.entryID) {
                return outer
            }
            region = nesting.parent(of: current)
        }
        return nil
    }

    private static func innermostTry(containing id: StableID, nesting: RegionNesting) -> FlowRegion? {
        var region = nesting.innermost(containing: id)
        while let current = region, current.kind != .try, current.kind != .do {
            region = nesting.parent(of: current)
        }
        return region
    }
}
