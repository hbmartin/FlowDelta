/// Limits on how much of a function's path space a path delta explores and reports.
public struct FlowPathOptions: Codable, Hashable, Sendable {
    /// The most path changes one function reports. Later changes in report order are dropped.
    public var maximumPathChanges: Int
    /// The most edges the path search follows in one function, shared between its old and new graphs.
    public var maximumSearchSteps: Int

    public init(maximumPathChanges: Int = 64, maximumSearchSteps: Int = 20000) {
        self.maximumPathChanges = maximumPathChanges
        self.maximumSearchSteps = maximumSearchSteps
    }
}

/// How a path changed between the old and the new graph.
public enum FlowPathChangeKind: String, Codable, CaseIterable, Sendable {
    /// Only the new graph has the path.
    case added
    /// Only the old graph has the path.
    case removed
    /// Both graphs take the same decisions, but the path ends differently: another way out, or another loop header.
    case retargeted
    /// Both graphs have the path and it ends the same way, but a step on it changed.
    case modified
}

/// The way out of a decision a path takes: the kind and label of the edge it follows.
public struct FlowPathBranch: Codable, Hashable, Sendable {
    public let kind: FlowEdgeKind
    public let label: String?

    public init(kind: FlowEdgeKind, label: String? = nil) {
        self.kind = kind
        self.label = label
    }
}

/// A decision on a path: the node with more than one way out, as a `FlowNodeDelta` ID, and the branch taken.
public struct FlowPathDecision: Codable, Hashable, Sendable {
    public let nodeID: StableID
    public let branch: FlowPathBranch

    public init(nodeID: StableID, branch: FlowPathBranch) {
        self.nodeID = nodeID
        self.branch = branch
    }
}

/// What identifies a path within its graph: where it starts and the decisions it takes.
///
/// A path starts at the entry or, after a loop's back edge, at the loop's header. Its decisions are the nodes with
/// more than one way out, in path order. A statement whose only other way out is an implicit throw (a Swift `try`,
/// say) counts as a decision only where the path throws, so paths that run past a `try` do not list it.
public struct FlowPathSignature: Codable, Hashable, Sendable {
    /// The `FlowNodeDelta` ID of the entry or loop header the path starts at.
    public let start: StableID
    /// Whether `start` is the entry rather than a loop header, so the path runs from the function's start rather than
    /// from a later iteration.
    public let startsAtEntry: Bool
    public let decisions: [FlowPathDecision]

    public init(start: StableID, decisions: [FlowPathDecision], startsAtEntry: Bool = true) {
        self.start = start
        self.startsAtEntry = startsAtEntry
        self.decisions = decisions
    }
}

/// Where a path ends.
public struct FlowPathTerminal: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        /// The function returns or falls off its end.
        case exit
        /// The function throws out.
        case errorExit
        /// The path takes a loop's back edge, or an edge into a loop with several entries, to `headerID`.
        case loopBack
        /// The path stops at a node with no way out that is neither exit.
        case deadEnd
    }

    public let kind: Kind
    /// The `FlowNodeDelta` ID the back edge returns to, for `loopBack`.
    public let headerID: StableID?
    /// The label of the node the back edge returns to, for `loopBack`.
    public let headerLabel: String?
    /// The `FlowNodeDelta` ID of the path's last statement: the last node that is not an entry, an exit or a
    /// builder-synthesized node. Nil when the path has none.
    public let lastStatementID: StableID?

    public init(kind: Kind, headerID: StableID? = nil, headerLabel: String? = nil, lastStatementID: StableID? = nil) {
        self.kind = kind
        self.headerID = headerID
        self.headerLabel = headerLabel
        self.lastStatementID = lastStatementID
    }

    /// Whether `other` ends the same way: the same kind and loop header. The last statement does not count, so a
    /// path that gains or loses a statement at its end still ends the same way.
    public func endsLike(_ other: FlowPathTerminal) -> Bool {
        kind == other.kind && headerID == other.headerID
    }
}

/// Which of a change's paths a step lies on.
public enum FlowPathPresence: String, Codable, CaseIterable, Sendable {
    case both
    case old
    case new
}

/// A node a path passes through.
public struct FlowPathStep: Codable, Hashable, Sendable {
    /// The `FlowNodeDelta` ID.
    public let nodeID: StableID
    /// The node's label in the new graph, or in the old graph for a step only the old path takes.
    public let label: String
    /// The node delta's state.
    public let state: DeltaState
    public let presence: FlowPathPresence

    public init(nodeID: StableID, label: String, state: DeltaState, presence: FlowPathPresence) {
        self.nodeID = nodeID
        self.label = label
        self.state = state
        self.presence = presence
    }
}

/// One path the change added, removed, retargeted or modified.
public struct FlowPathChange: Codable, Hashable, Sendable, Identifiable {
    /// Derived from the function, the kind and the edges each path takes, so it is the same on every run.
    public let id: StableID
    public let kind: FlowPathChangeKind
    /// The new path's signature, or the old path's for a removed path.
    public let signature: FlowPathSignature
    /// The old path's signature, when the change has both paths and their signatures differ (a decision was added to
    /// or removed from the path).
    public let oldSignature: FlowPathSignature?
    /// The nodes the paths pass through, from start to end. A change with both paths merges them: steps both take
    /// appear once, in the new path's order, and steps only one takes appear where that path takes them.
    public let steps: [FlowPathStep]
    /// Where the new path ends, or the old path for a removed path.
    public let terminal: FlowPathTerminal
    /// Where the old path ended, for a retargeted path.
    public let oldTerminal: FlowPathTerminal?
    /// The base label of the last statement when the path was retargeted.
    public let oldTerminalLabel: String?
    /// The control-flow edge delta IDs of each route, in traversal order, including a closing back edge.
    /// Nil for an absent route or a report written without edge IDs.
    public let oldEdgeIDs: [StableID]?
    public let newEdgeIDs: [StableID]?

    public init(
        id: StableID,
        kind: FlowPathChangeKind,
        signature: FlowPathSignature,
        oldSignature: FlowPathSignature? = nil,
        steps: [FlowPathStep],
        terminal: FlowPathTerminal,
        oldTerminal: FlowPathTerminal? = nil
    ) {
        self.init(
            id: id,
            kind: kind,
            signature: signature,
            oldSignature: oldSignature,
            steps: steps,
            terminal: terminal,
            oldTerminal: oldTerminal,
            oldTerminalLabel: nil,
            oldEdgeIDs: nil,
            newEdgeIDs: nil
        )
    }

    init(
        id: StableID,
        kind: FlowPathChangeKind,
        signature: FlowPathSignature,
        oldSignature: FlowPathSignature?,
        steps: [FlowPathStep],
        terminal: FlowPathTerminal,
        oldTerminal: FlowPathTerminal?,
        oldTerminalLabel: String?,
        oldEdgeIDs: [StableID]?,
        newEdgeIDs: [StableID]?
    ) {
        self.id = id
        self.kind = kind
        self.signature = signature
        self.oldSignature = oldSignature
        self.steps = steps
        self.terminal = terminal
        self.oldTerminal = oldTerminal
        self.oldTerminalLabel = oldTerminalLabel
        self.oldEdgeIDs = oldEdgeIDs
        self.newEdgeIDs = newEdgeIDs
    }
}

/// How many paths each graph has, counted with every back edge cut as Ball–Larus count them: the paths from the
/// entry and from each loop header, each ending at an exit, a dead end or a back edge.
///
/// Counts saturate: `Int.max` means at least that many.
public struct FlowPathCounts: Codable, Hashable, Sendable {
    /// The old graph's paths, or nil without an old graph.
    public let old: Int?
    /// The new graph's paths, or nil without a new graph.
    public let new: Int?

    public init(old: Int?, new: Int?) {
        self.old = old
        self.new = new
    }
}

/// How many path changes of each kind a function has, counted before `FlowPathOptions.maximumPathChanges` leaves any
/// out.
public struct FlowPathChangeCounts: Codable, Hashable, Sendable {
    public let added: Int
    public let removed: Int
    public let retargeted: Int
    public let modified: Int

    public init(added: Int, removed: Int, retargeted: Int, modified: Int) {
        self.added = added
        self.removed = removed
        self.retargeted = retargeted
        self.modified = modified
    }

    /// The counts of `kinds`, one per path change.
    public init(_ kinds: some Sequence<FlowPathChangeKind>) {
        let kinds = Array(kinds)
        self.init(
            added: kinds.count { $0 == .added },
            removed: kinds.count { $0 == .removed },
            retargeted: kinds.count { $0 == .retargeted },
            modified: kinds.count { $0 == .modified }
        )
    }

    public var total: Int {
        added + removed + retargeted + modified
    }

    public func count(of kind: FlowPathChangeKind) -> Int {
        switch kind {
        case .added: added
        case .removed: removed
        case .retargeted: retargeted
        case .modified: modified
        }
    }
}

/// Why a path delta is incomplete.
public struct FlowPathDiagnostic: Codable, Hashable, Sendable {
    public enum Code: String, Codable, CaseIterable, Sendable {
        /// The search or the report reached a limit in `FlowPathOptions`.
        case resourceLimit
        /// The function delta has neither an old nor a new graph.
        case missingGraph
    }

    public let code: Code
    public let message: String

    public init(code: Code, message: String) {
        self.code = code
        self.message = message
    }
}
