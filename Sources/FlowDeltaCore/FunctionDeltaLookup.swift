/// Function deltas indexed by entity ID and function ID, built once, so a review finds a change's delta without
/// comparing the change with every delta's.
public struct FunctionDeltaLookup: Sendable {
    private let functions: [FunctionFlowDelta]
    /// Delta positions by `EntityChange.entityID`, in delta order.
    private let positionsByEntityID: [StableID?: [Int]]
    /// The first delta position of each function ID.
    private let positionsByID: [StableID: Int]

    /// Indexes `functions`; when several match a query, the first in this order wins.
    public init(_ functions: [FunctionFlowDelta]) {
        self.functions = functions
        var positionsByEntityID: [StableID?: [Int]] = [:]
        var positionsByID: [StableID: Int] = [:]
        for (position, function) in functions.enumerated() {
            positionsByEntityID[function.entityChange.entityID, default: []].append(position)
            if positionsByID[function.id] == nil {
                positionsByID[function.id] = position
            }
        }
        self.positionsByEntityID = positionsByEntityID
        self.positionsByID = positionsByID
    }

    /// Indexes every function delta of `report`, in file order.
    public init(report: RevisionFlowDeltaReport) {
        self.init(report.functionDeltas)
    }

    /// The number of indexed deltas.
    public var count: Int {
        functions.count
    }

    /// The first delta whose entity change equals `change`, or nil when the change has none. Only the deltas of
    /// the change's entity are compared.
    public func function(for change: EntityChange) -> FunctionFlowDelta? {
        positionsByEntityID[change.entityID]?.lazy.map { functions[$0] }.first { $0.entityChange == change }
    }

    /// The first delta of the entity with this ID (an `EntityChange.entityID`).
    public func function(forEntityID entityID: StableID) -> FunctionFlowDelta? {
        positionsByEntityID[entityID]?.first.map { functions[$0] }
    }

    /// The first delta with this ID.
    public func function(withID id: StableID) -> FunctionFlowDelta? {
        positionsByID[id].map { functions[$0] }
    }
}
