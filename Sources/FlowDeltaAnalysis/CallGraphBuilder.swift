import FlowDeltaCore
import FlowDeltaParse
import Foundation
#if canImport(OSLog)
    import OSLog
#endif

/// Builds the call graph of a revision's callables: a node for each changed or unchanged callable in the analyzed
/// files, an external node for each name a call resolves to none of them, and an edge for each caller and callee pair,
/// whose state says whether the base, the target or both make the call.
///
/// `CallResolver` decides where each call goes, by its receiver's type where one is known, and records how on the
/// edge (`CallGraphEdge.resolution`).
public struct CallGraphBuilder: Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "CallGraph")

    public init() {}

    /// Builds the call graph of the callables among `changes`, for a caller that has no file snapshots: as
    /// `build(files:)` does for one file that holds every change and has no text. Without the files' imports, a Go
    /// package's or Python module's function and an imported function in another file or Swift module resolve to the
    /// external node, and Swift type aliases are unknown.
    ///
    /// When the task is cancelled, stops at the next change and returns an empty graph, so a caller that can be
    /// cancelled checks for cancellation before using it.
    public func build(from changes: [EntityChange]) -> CallGraph {
        let placeholder = SourceSnapshot(path: "", revision: RevisionIdentity(""), language: .swift, text: "")
        return build(files: [FileFlowDelta(
            comparison: FileComparison(old: nil, new: placeholder),
            entityChanges: changes,
            functionDeltas: []
        )])
    }

    /// Builds the call graph of the callables among the files' entity changes. It reads the files' snapshots for
    /// their imports and Swift type aliases, and neither function deltas nor diagnostics, so a file built with
    /// `functionDeltas: []` builds the same graph.
    ///
    /// When the task is cancelled, stops at the next change and returns an empty graph, so a caller that can be
    /// cancelled checks for cancellation before using it.
    public func build(files: [FileFlowDelta]) -> CallGraph {
        build(files: files, limits: .default)
    }

    /// Builds from standalone snapshots using the caller's syntax limits for Python namespace facts.
    public func build(files: [FileFlowDelta], limits: AnalysisLimits) -> CallGraph {
        var imported = RevisionPythonImports()
        let parser = SourceSyntaxParser()
        for file in files {
            if Task.isCancelled {
                return CallGraph(nodes: [], edges: [])
            }
            if let old = file.comparison.old, old.language == .python, imported.base[old.path] == nil {
                imported.base[old.path] = Self.pythonImports(for: old, side: "base", parser: parser, limits: limits)
            }
            if let new = file.comparison.new, new.language == .python, imported.target[new.path] == nil {
                imported.target[new.path] = Self.pythonImports(for: new, side: "target", parser: parser, limits: limits)
            }
        }
        return build(files: files, pythonImports: imported)
    }

    private static func pythonImports(
        for snapshot: SourceSnapshot, side: String, parser: SourceSyntaxParser, limits: AnalysisLimits
    ) -> PythonModuleImports {
        do {
            return try PythonModuleImports(root: parser.parse(snapshot, limits: limits).root)
        } catch {
            if !(error is CancellationError) {
                let detail = String(describing: error)
                logger
                    .warning(
                        "Python namespace unavailable for \(side, privacy: .public) \(snapshot.path, privacy: .public): \(detail, privacy: .public)"
                    )
            }
            return .unavailable
        }
    }

    func build(files: [FileFlowDelta], pythonImports: RevisionPythonImports) -> CallGraph {
        let empty = CallGraph(nodes: [], edges: [])
        guard let callables = Self.callableNodes(in: files), !Task.isCancelled else { return empty }
        var nodes = callables.nodes
        let resolver = CallResolver(files: files, callables: callables.callers, pythonImports: pythonImports)
        var base = ResolvedPairs()
        var target = ResolvedPairs()
        for (change, caller) in callables.callers {
            guard !Task.isCancelled else { return empty }
            let callees = resolver.callees(of: change, node: caller)
            for callee in callees.base {
                base.insert(caller: caller, callee: callee, nodes: &nodes)
            }
            for callee in callees.target {
                target.insert(caller: caller, callee: callee, nodes: &nodes)
            }
        }

        let edges = base.pairs.union(target.pairs).map { pair in
            let state: DeltaState = switch (base.pairs.contains(pair), target.pairs.contains(pair)) {
            case (true, false): .removed
            case (false, true): .added
            case (true, true), (false, false): .retained
            }
            return CallGraphEdge(
                caller: pair.caller,
                callee: pair.callee,
                state: state,
                resolution: Self.stronger(base.resolutions[pair], target.resolutions[pair])
            )
        }
        let graph = CallGraph(nodes: Array(nodes.values), edges: edges)
        Self.logger.notice("Built call-graph delta with \(graph.nodes.count) nodes and \(graph.edges.count) edges")
        return graph
    }

    /// The node of each callable change in the files, and the changes with their nodes in file order; nil when the
    /// task is cancelled first.
    private static func callableNodes(
        in files: [FileFlowDelta]
    ) -> (nodes: [StableID: CallGraphNode], callers: [(change: EntityChange, node: StableID)])? {
        var nodes: [StableID: CallGraphNode] = [:]
        var callers: [(change: EntityChange, node: StableID)] = []
        var collisions: [StableID: Int] = [:]
        for file in files {
            for change in file.entityChanges where isCallable(change.old?.kind ?? change.new?.kind) {
                guard !Task.isCancelled else { return nil }
                guard let entity = change.new ?? change.old else { continue }
                let original = CallGraphNode.stableID(for: change)
                let id: StableID
                if nodes[original] != nil, SourceLanguage(path: entity.path).map(MemberFamily.init) == .script {
                    // Blocks and ambient modules can contain distinct callables with identical source signatures.
                    collisions[original, default: 0] += 1
                    id = StableID(
                        namespace: "script-call-node",
                        components: [original.rawValue, String(collisions[original] ?? 0)]
                    )
                } else {
                    id = original
                }
                nodes[id] = CallGraphNode(
                    id: id,
                    name: entity.qualifiedName,
                    path: entity.path,
                    range: entity.range,
                    state: deltaState(for: change.kind)
                )
                callers.append((change, id))
            }
        }
        return (nodes, callers)
    }

    /// Where a call goes: a callable's node, with how the call found it, or the external node of the called name.
    enum Callee: Hashable {
        case node(StableID, CallResolution)
        case external(String)
    }

    /// The stronger of two resolutions of one pair: `index`, then `direct` and `receiver`, then `name`, then none.
    /// Of `direct` and `receiver`, `direct` wins, so the choice does not depend on which was found first.
    static func stronger(_ first: CallResolution?, _ second: CallResolution?) -> CallResolution? {
        guard let first else { return second }
        guard let second else { return first }
        func strength(_ resolution: CallResolution) -> (Int, Int) {
            let rank = switch resolution {
            case .index: 3
            case .direct, .receiver: 2
            case .name: 1
            }
            return (rank, -(CallResolution.allCases.firstIndex(of: resolution) ?? 0))
        }
        return strength(second) > strength(first) ? second : first
    }

    private static func deltaState(for kind: EntityChangeKind) -> DeltaState {
        switch kind {
        case .added: .added
        case .removed: .removed
        case .modified, .moved, .renamed: .modified
        case .unchanged: .retained
        }
    }

    static func isCallable(_ kind: EntityKind?) -> Bool {
        switch kind {
        case .function, .method, .initializer, .deinitializer, .subscriptDeclaration, .operatorDeclaration:
            true
        case .type, .typeExtension, .topLevelBinding, nil:
            false
        }
    }
}

/// The caller and callee pairs that one side's bodies call, with each pair's strongest resolution.
private struct ResolvedPairs {
    private(set) var pairs: Set<CallPair> = []
    private(set) var resolutions: [CallPair: CallResolution] = [:]

    /// Records a call, adding the external node of its name when it resolves to no callable.
    mutating func insert(caller: StableID, callee: CallGraphBuilder.Callee, nodes: inout [StableID: CallGraphNode]) {
        switch callee {
        case let .node(id, resolution):
            let pair = CallPair(caller: caller, callee: id)
            pairs.insert(pair)
            resolutions[pair] = CallGraphBuilder.stronger(resolutions[pair], resolution)
        case let .external(name):
            let id = StableID(namespace: "external-call-node", components: [name])
            if nodes[id] == nil {
                nodes[id] = CallGraphNode(id: id, name: name, state: .retained, external: true)
            }
            pairs.insert(CallPair(caller: caller, callee: id))
        }
    }
}

private struct CallPair: Hashable {
    let caller: StableID
    let callee: StableID
}
