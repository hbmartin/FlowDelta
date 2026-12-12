import Foundation

public struct CallGraphNode: Codable, Hashable, Sendable, Identifiable {
    public let id: StableID
    public let name: String
    public let path: String?
    public let range: SourceRange?
    public let state: DeltaState
    public let external: Bool

    public init(
        id: StableID,
        name: String,
        path: String? = nil,
        range: SourceRange? = nil,
        state: DeltaState,
        external: Bool = false
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.range = range
        self.state = state
        self.external = external
    }
}

/// How a call edge found its callee, from the strongest evidence to the weakest heuristic.
public enum CallResolution: String, Codable, CaseIterable, Sendable {
    /// A call to a free function by its name, or to a function that a module or package name qualifies, such as Go's
    /// `pkg.F()`.
    case direct
    /// A call to a member through a receiver whose type is known, such as `self.f()`, `Frame.f()` or a variable named
    /// after the callee's type.
    case receiver
    /// A call to a member through a receiver whose type is unknown, matched only because the member's name is unique
    /// in the analyzed files and not a common one.
    case name
    /// A call that a compiler index store or a SCIP index records.
    case index
}

public struct CallGraphEdge: Codable, Hashable, Sendable, Identifiable {
    public let id: StableID
    public let caller: StableID
    public let callee: StableID
    public let state: DeltaState
    /// How the edge found its callee, or nil in a report that predates resolutions or for an edge whose builder does
    /// not say.
    public let resolution: CallResolution?

    /// Creates an edge. Its ID depends only on the caller and the callee, never on the state or the resolution.
    public init(
        id: StableID? = nil,
        caller: StableID,
        callee: StableID,
        state: DeltaState
    ) {
        self.init(id: id, caller: caller, callee: callee, state: state, resolution: nil)
    }

    /// Creates an edge with the evidence used to resolve the call.
    public init(
        id: StableID? = nil,
        caller: StableID,
        callee: StableID,
        state: DeltaState,
        resolution: CallResolution?
    ) {
        self.id = id ?? StableID(
            namespace: "call-edge",
            components: [caller.rawValue, callee.rawValue]
        )
        self.caller = caller
        self.callee = callee
        self.state = state
        self.resolution = resolution
    }
}

public struct CallGraph: Codable, Hashable, Sendable {
    public let nodes: [CallGraphNode]
    public let edges: [CallGraphEdge]

    public init(nodes: [CallGraphNode], edges: [CallGraphEdge]) {
        self.nodes = nodes.sorted { $0.id < $1.id }
        self.edges = edges.sorted { $0.id < $1.id }
    }

    public func neighborhood(around roots: Set<StableID>, radius: Int = 1) -> CallGraph {
        precondition(radius >= 0)
        var included = roots
        var frontier = roots
        for _ in 0 ..< radius {
            var next: Set<StableID> = []
            for edge in edges where frontier.contains(edge.caller) || frontier.contains(edge.callee) {
                next.insert(edge.caller)
                next.insert(edge.callee)
            }
            next.subtract(included)
            included.formUnion(next)
            frontier = next
            if frontier.isEmpty {
                break
            }
        }
        return CallGraph(
            nodes: nodes.filter { included.contains($0.id) },
            edges: edges.filter { included.contains($0.caller) && included.contains($0.callee) }
        )
    }
}

public protocol CallGraphEnriching: Sendable {
    func enrich(_ graph: CallGraph, sourceFiles: [String]) throws -> CallGraph
}
