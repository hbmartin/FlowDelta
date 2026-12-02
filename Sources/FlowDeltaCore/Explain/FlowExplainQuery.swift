/// What to explain: one node, one function, or the code on one line.
///
/// It encodes as `{"node":{"id":…}}`, `{"function":{"name":…}}` or `{"location":{"path":…,"line":…}}`, where a
/// location read on a side asked for also has `"side":"base"` or `"side":"target"`.
public enum FlowExplainQuery: Codable, Hashable, Sendable, CustomStringConvertible {
    /// A node delta's ID, or the ID of its node in the old or new graph. A node delta ID wins over a graph node ID.
    case node(id: StableID)
    /// A function's qualified name as the report records it, such as `Cart.total(items: [Item])`. Without an exact
    /// match, the name also matches the qualified name without its parameter clause (`Cart.total`), a trailing part
    /// of either after a dot (`total(items: [Item])`, `total`), or the declaration's own name.
    case function(name: String)
    /// A 1-based line of the file at the repository-relative `path` on `side`.
    ///
    /// The line resolves to the innermost function delta whose declaration on that side is in `path` and covers
    /// the line, then to the node in it the line belongs to, if any: the innermost of the nodes covering the line,
    /// and among nodes beside one another, a changed node, then a statement rather than a decision's header, then
    /// the first in source order.
    ///
    /// Without a `side`, the line is read in the target, and in the base only when no target callable in `path`,
    /// changed or not, covers it, as in code a revision removed.
    case location(path: String, line: Int, side: FlowExplainSide? = nil)

    /// The query as a reader names it: `node <ID>`, the function name as a code span, or `path:line`, followed by
    /// `in the base` or `in the target` for a side asked for.
    public var description: String {
        switch self {
        case let .node(id): "node \(id.rawValue)"
        case let .function(name): FlowWalkthrough.code(name)
        case let .location(path, line, side): "\(path):\(line)" + (side.map { " in the \($0.rawValue)" } ?? "")
        }
    }
}

/// The revision of a file a line is read in.
public enum FlowExplainSide: String, Codable, CaseIterable, Sendable {
    /// The revision the report compares from.
    case base
    /// The revision the report compares to.
    case target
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
    /// The 0-based line the node or function starts on, on `side`.
    public let line: Int?
    /// The side `path` and `line` are read on: the target, or the base when only the base has the node or function.
    public let side: FlowExplainSide

    public init(
        functionID: StableID,
        functionName: String,
        path: String,
        nodeID: StableID? = nil,
        label: String? = nil,
        line: Int? = nil,
        side: FlowExplainSide = .target
    ) {
        self.functionID = functionID
        self.functionName = functionName
        self.path = path
        self.nodeID = nodeID
        self.label = label
        self.line = line
        self.side = side
    }

    /// `Name in path:line` for a function, and `` `label` in Name at path:line `` for a node, with a 1-based line
    /// and ` (base)` after a base location.
    public var description: String {
        let location = (line.map { "\(path):\($0 + 1)" } ?? path) + (side == .base ? " (base)" : "")
        guard nodeID != nil else { return "\(functionName) in \(location)" }
        return "\(FlowWalkthrough.code(label)) in \(functionName) at \(location)"
    }
}
