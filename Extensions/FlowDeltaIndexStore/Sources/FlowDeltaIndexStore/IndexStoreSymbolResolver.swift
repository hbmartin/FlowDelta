import FlowDeltaCore
import Foundation
import IndexStoreDB

/// Finds the call-graph node of an index-store symbol, and how it found it.
///
/// - A symbol defined inside exactly one internal node is that node, found by `.index`. Definitions in the analyzed
///   source files are read up front; any other symbol's definitions are looked up when it is first met.
/// - Otherwise the only internal node with the symbol's full name, or failing that its simple name, is found by
///   `.name`. Names match only internal nodes that no definition in the source files located, since a located node
///   is already known by its own symbol. A reader outside test paths never matches a node in a test path
///   (`SourcePathRole`); a reader in a test path matches any node.
/// - Any other symbol is an external node: an existing one with the same full name, or a new one for its USR.
struct IndexStoreSymbolResolver {
    struct Match: Equatable {
        let id: StableID
        let resolution: CallResolution
    }

    /// The internal nodes, in ID order.
    private let internalNodes: [CallGraphNode]
    private let internalByID: [StableID: CallGraphNode]
    /// Internal nodes' paths with symbolic links resolved, by node ID.
    private let resolvedPaths: [StableID: String]
    /// A symbol's definition and declaration locations anywhere in the index, by USR.
    private let definitions: (String) -> [SymbolLocation]
    /// The internal nodes that a definition in the source files lies inside.
    private(set) var locatedNodes: Set<StableID> = []
    /// The external nodes the resolver added, by ID.
    private(set) var addedNodes: [StableID: CallGraphNode] = [:]
    private var unlocatedByCanonicalName: [String: [CallGraphNode]] = [:]
    private var unlocatedBySimpleName: [String: [CallGraphNode]] = [:]
    private var externalByCanonicalName: [String: [CallGraphNode]]
    private var nodesInFile: [String: [CallGraphNode]] = [:]
    private var nodeOfUSR: [String: StableID] = [:]
    private var usrsWithoutNode: Set<String> = []

    /// A resolver for `graph`'s nodes, which locates the symbols of `sourceDefinitions`, the definition and
    /// declaration occurrences in the analyzed source files.
    init(
        graph: CallGraph,
        sourceDefinitions: [SymbolOccurrence],
        definitions: @escaping (String) -> [SymbolLocation]
    ) {
        internalNodes = graph.nodes.filter { !$0.external }
        internalByID = Dictionary(internalNodes.map { ($0.id, $0) }) { first, _ in first }
        resolvedPaths = internalByID.compactMapValues { $0.path.map(Self.resolvedPath) }
        externalByCanonicalName = Dictionary(grouping: graph.nodes.filter(\.external)) { Self.canonicalName($0.name) }
        self.definitions = definitions
        for occurrence in sourceDefinitions {
            if let id = node(at: occurrence.location) {
                nodeOfUSR[occurrence.symbol.usr] = id
                locatedNodes.insert(id)
            }
        }
        let unlocated = internalNodes.filter { !locatedNodes.contains($0.id) }
        unlocatedByCanonicalName = Dictionary(grouping: unlocated) { Self.canonicalName($0.name) }
        unlocatedBySimpleName = Dictionary(grouping: unlocated) { Self.simpleName($0.name) }
    }

    /// The node of `symbol` as read from `readerPath`, a repository-relative or absolute path whose test role decides
    /// which nodes its name can match.
    mutating func match(_ symbol: Symbol, readerPath: String) -> Match {
        if let id = located(symbol.usr) {
            return Match(id: id, resolution: .index)
        }
        let canonical = Self.canonicalName(symbol.name)
        let readerIsTest = SourcePathRole.isTest(readerPath)
        if let id = only(unlocatedByCanonicalName[canonical], readerIsTest: readerIsTest)
            ?? only(unlocatedBySimpleName[Self.simpleName(symbol.name)], readerIsTest: readerIsTest)
        {
            return Match(id: id, resolution: .name)
        }
        return Match(id: external(symbol, canonical: canonical), resolution: .index)
    }

    /// The path of an internal node, or nil for an external node or a node without a path.
    func path(of id: StableID) -> String? {
        internalByID[id]?.path
    }

    /// The name without its parameter clause and without the types or modules before its last `.`.
    static func simpleName(_ name: String) -> String {
        let withoutParameters = name.split(separator: "(", maxSplits: 1).first.map(String.init) ?? name
        return withoutParameters.split(separator: ".").last.map(String.init) ?? withoutParameters
    }

    static func canonicalName(_ name: String) -> String {
        name.filter { !$0.isWhitespace }
    }

    private static func resolvedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardized.path
    }

    /// The internal node a definition of `usr` lies inside, looking the definitions up once per USR.
    private mutating func located(_ usr: String) -> StableID? {
        if let id = nodeOfUSR[usr] {
            return id
        }
        guard !usrsWithoutNode.contains(usr) else { return nil }
        for location in definitions(usr) {
            if let id = node(at: location) {
                nodeOfUSR[usr] = id
                return id
            }
        }
        usrsWithoutNode.insert(usr)
        return nil
    }

    /// The only candidate the reader can see, or nil when it sees none or several.
    private func only(_ candidates: [CallGraphNode]?, readerIsTest: Bool) -> StableID? {
        let visible = (candidates ?? []).filter { readerIsTest || !SourcePathRole.isTest($0.path ?? "") }
        return visible.count == 1 ? visible.first?.id : nil
    }

    private mutating func external(_ symbol: Symbol, canonical: String) -> StableID {
        if let existing = externalByCanonicalName[canonical]?.map(\.id).min() {
            return existing
        }
        let id = StableID(namespace: "indexstore-call-node", components: [symbol.usr])
        let added = CallGraphNode(id: id, name: symbol.name, state: .retained, external: true)
        externalByCanonicalName[canonical, default: []].append(added)
        addedNodes[id] = added
        return id
    }

    /// The only internal node whose path names the location's file and whose lines hold the location.
    private mutating func node(at location: SymbolLocation) -> StableID? {
        let line = max(0, location.line - 1)
        let matches = nodes(inFile: location.path).filter { candidate in
            guard let range = candidate.range else { return false }
            return range.start.line <= line && line <= range.end.line
        }
        return matches.count == 1 ? matches.first?.id : nil
    }

    /// The internal nodes with a range whose path is the indexed file's, or a relative path it ends with.
    private mutating func nodes(inFile indexedPath: String) -> [CallGraphNode] {
        if let cached = nodesInFile[indexedPath] {
            return cached
        }
        let resolved = Self.resolvedPath(indexedPath)
        let inFile = internalNodes.filter { candidate in
            guard let path = candidate.path, candidate.range != nil else { return false }
            return resolvedPaths[candidate.id] == resolved || resolved.hasSuffix("/\(path)")
        }
        nodesInFile[indexedPath] = inFile
        return inFile
    }
}
