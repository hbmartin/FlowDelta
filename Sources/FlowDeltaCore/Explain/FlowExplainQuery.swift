/// What to explain: one node, one function, or the code on one line.
///
/// It encodes as `{"node":{"id":…}}`, `{"function":{"name":…}}` or `{"location":{"path":…,"line":…}}`.
public enum FlowExplainQuery: Codable, Hashable, Sendable, CustomStringConvertible {
    /// A node delta's ID, or the ID of its node in the old or new graph. A node delta ID wins over a graph node ID.
    case node(id: StableID)
    /// A function's qualified name as the report records it, such as `Cart.total(items: [Item])`. Without an exact
    /// match, the name also matches the qualified name without its parameter clause (`Cart.total`), a trailing part
    /// of either after a dot (`total(items: [Item])`, `total`), or the declaration's own name.
    case function(name: String)
    /// A 1-based line of the file at the repository-relative `path` in the target, or in the base when no target
    /// declaration covers the line, as in code a revision removed. It resolves to the innermost node whose source
    /// range covers the line, otherwise to the innermost function whose declaration does.
    case location(path: String, line: Int)

    /// The query as a reader names it: `node <ID>`, the function name as a code span, or `path:line`.
    public var description: String {
        switch self {
        case let .node(id): "node \(id.rawValue)"
        case let .function(name): FlowWalkthrough.code(name)
        case let .location(path, line): "\(path):\(line)"
        }
    }
}

/// Why a query explains nothing.
public enum FlowExplainError: Error, Hashable, Sendable, CustomStringConvertible {
    /// No node, function or line in the report matches the query.
    case notFound(FlowExplainQuery)
    /// The query matches more than one node or function, listed by path, line, name and ID.
    case ambiguous(FlowExplainQuery, candidates: [FlowExplainCandidate])

    public var description: String {
        switch self {
        case let .notFound(query):
            return "Nothing in the delta matches \(query)."
        case let .ambiguous(query, candidates):
            let noun = candidates.contains { $0.nodeID != nil } ? "nodes" : "functions"
            let list = candidates.map(\.description).joined(separator: ", ")
            return "\(query) matches \(candidates.count) \(noun): \(list)."
        }
    }
}

/// One of the nodes or functions an ambiguous query matches.
public struct FlowExplainCandidate: Codable, Hashable, Sendable, CustomStringConvertible {
    /// The function delta's ID.
    public let functionID: StableID
    /// The function delta's display name.
    public let functionName: String
    /// The repository-relative path of the function's file.
    public let path: String
    /// The node delta's ID, for a node candidate.
    public let nodeID: StableID?
    /// The node's label, for a node candidate.
    public let label: String?
    /// The 0-based line the node or function starts on, in the target, or in the base when only the base has it.
    public let line: Int?

    public init(
        functionID: StableID,
        functionName: String,
        path: String,
        nodeID: StableID? = nil,
        label: String? = nil,
        line: Int? = nil
    ) {
        self.functionID = functionID
        self.functionName = functionName
        self.path = path
        self.nodeID = nodeID
        self.label = label
        self.line = line
    }

    /// `Name in path:line` for a function, and `` `label` in Name at path:line `` for a node, with a 1-based line.
    public var description: String {
        let location = line.map { "\(path):\($0 + 1)" } ?? path
        guard nodeID != nil else { return "\(functionName) in \(location)" }
        return "\(FlowWalkthrough.code(label)) in \(functionName) at \(location)"
    }
}
