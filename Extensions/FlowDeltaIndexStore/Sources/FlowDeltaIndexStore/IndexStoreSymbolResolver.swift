import FlowDeltaCore
import Foundation
import IndexStoreDB

/// Finds the call-graph node of an index-store symbol, and how it found it.
///
/// - A symbol defined inside exactly one internal node is that node, found by `.index`. A definition lies inside a
///   node when its file is the node's and its line and column fall in the node's range. Implicit definitions, such
///   as a struct's synthesized `init()`, which the index places at the type's name, locate nothing. Definitions in
///   the analyzed source files are read up front; any other symbol's definitions are looked up when it is first met.
/// - Otherwise the only internal node with the symbol's full name, or failing that its simple name, is found by
///   `.name`. Names match only internal nodes that no definition in the source files located, since a located node
///   is already known by its own symbol. A reader outside test paths never matches a node in a test path
///   (`SourcePathRole`), judged by repository-relative paths; a reader in a test path matches any node.
/// - Any other symbol is an external node, found by `.index`: an existing one with the same full name, or a new one
///   for its USR.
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
    /// A symbol's definition and declaration occurrences anywhere in the index, by USR.
    private let definitions: (String) -> [SymbolOccurrence]
    /// The internal nodes that a definition in the source files lies inside.
    private(set) var locatedNodes: Set<StableID> = []
    /// The external nodes the resolver added, by ID.
    private(set) var addedNodes: [StableID: CallGraphNode] = [:]
    private var unlocatedByCanonicalName: [String: [CallGraphNode]] = [:]
    private var unlocatedBySimpleName: [String: [CallGraphNode]] = [:]
    private var externalByCanonicalName: [String: [CallGraphNode]]
    private var nodesInFile: [String: [CallGraphNode]] = [:]
    /// The directories that hold the repository-relative node paths, as the indexed files revealed them.
    private var roots: Set<String> = []
    private var relativePaths: [String: String?] = [:]
    private var nodeOfUSR: [String: StableID] = [:]
    private var usrsWithoutNode: Set<String> = []
    private var usrsWithUnmatchedDefinition: Set<String> = []
    private var sourceCoordinates: [String: [IndexedLine]?] = [:]

    /// A resolver for `graph`'s nodes, which locates the symbols of `sourceDefinitions`, the definition and
    /// declaration occurrences in the analyzed source files.
    init(
        graph: CallGraph,
        sourceDefinitions: [SymbolOccurrence],
        definitions: @escaping (String) -> [SymbolOccurrence]
    ) {
        internalNodes = graph.nodes.filter { !$0.external }
        internalByID = Dictionary(internalNodes.map { ($0.id, $0) }) { first, _ in first }
        resolvedPaths = internalByID.compactMapValues { $0.path.map(Self.resolvedPath) }
        externalByCanonicalName = Dictionary(grouping: graph.nodes.filter(\.external)) { Self.canonicalName($0.name) }
        self.definitions = definitions
        for occurrence in sourceDefinitions where !occurrence.roles.contains(.implicit) {
            if let id = node(at: occurrence.location) {
                nodeOfUSR[occurrence.symbol.usr] = id
                locatedNodes.insert(id)
            }
        }
        let unlocated = internalNodes.filter { !locatedNodes.contains($0.id) }
        unlocatedByCanonicalName = Dictionary(grouping: unlocated) { Self.canonicalName($0.name) }
        unlocatedBySimpleName = Dictionary(grouping: unlocated) { Self.simpleName($0.name) }
    }

    /// The node of `symbol` as read from `readerPath`, a repository-relative path whose test role decides which nodes
    /// its name can match. A reader whose path is unknown counts as production code.
    mutating func match(_ symbol: Symbol, readerPath: String?) -> Match {
        if let id = located(symbol.usr) {
            return Match(id: id, resolution: .index)
        }
        let canonical = Self.canonicalName(symbol.name)
        let readerIsTest = readerPath.map(SourcePathRole.isTest) ?? false
        let hasUnmatchedDefinition = usrsWithUnmatchedDefinition.contains(symbol.usr)
        if let id = only(
            unlocatedByCanonicalName[canonical], readerIsTest: readerIsTest, needsUnlocatedNode: hasUnmatchedDefinition
        ) ?? only(
            unlocatedBySimpleName[Self.simpleName(symbol.name)],
            readerIsTest: readerIsTest,
            needsUnlocatedNode: hasUnmatchedDefinition
        ) {
            return Match(id: id, resolution: .name)
        }
        return Match(id: external(symbol, canonical: canonical), resolution: .index)
    }

    /// The path of an internal node, or nil for an external node or a node without a path.
    func path(of id: StableID) -> String? {
        internalByID[id]?.path
    }

    /// The repository-relative path of an indexed file: the longest path of the nodes in it, or else its path below
    /// the deepest directory that holds another indexed file's nodes. Nil when neither is known.
    ///
    /// An indexed path is absolute, and the directories above the repository say nothing about its test role.
    mutating func relativePath(ofIndexed indexedPath: String) -> String? {
        if let cached = relativePaths[indexedPath] {
            return cached
        }
        let pathsInFile = nodes(inFile: indexedPath).compactMap(\.path)
        let relative = pathsInFile.max { ($0.count, $0) < ($1.count, $1) }
            ?? Self.relative(Self.resolvedPath(indexedPath), below: roots)
        relativePaths[indexedPath] = relative
        return relative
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

    /// The path below the deepest of `roots` that holds it, or nil when none does.
    private static func relative(_ path: String, below roots: Set<String>) -> String? {
        let root = roots.filter { path.hasPrefix($0 + "/") }.max { ($0.count, $0) < ($1.count, $1) }
        return root.map { String(path.dropFirst($0.count + 1)) }
    }

    /// The internal node an explicit definition of `usr` lies inside, looking the definitions up once per USR.
    private mutating func located(_ usr: String) -> StableID? {
        if let id = nodeOfUSR[usr] {
            return id
        }
        guard !usrsWithoutNode.contains(usr) else { return nil }
        for occurrence in definitions(usr) where !occurrence.roles.contains(.implicit) {
            if let id = node(at: occurrence.location) {
                nodeOfUSR[usr] = id
                locatedNodes.insert(id)
                return id
            }
            usrsWithUnmatchedDefinition.insert(usr)
        }
        usrsWithoutNode.insert(usr)
        return nil
    }

    /// The only candidate the reader can see, or nil when it sees none or several.
    private func only(_ candidates: [CallGraphNode]?, readerIsTest: Bool, needsUnlocatedNode: Bool) -> StableID? {
        let visible = (candidates ?? []).filter { candidate in
            (readerIsTest || !SourcePathRole.isTest(candidate.path ?? ""))
                && (!needsUnlocatedNode || candidate.path == nil || candidate.range == nil)
        }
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

    /// The only internal node whose path names the location's file and whose range holds the location: its lines,
    /// and on its first and last line, its columns.
    ///
    private mutating func node(at location: SymbolLocation) -> StableID? {
        guard location.line > 0, location.utf8Column > 0 else { return nil }
        let line = location.line - 1
        let candidates = nodes(inFile: location.path)
        guard !candidates.isEmpty, let column = utf16Column(at: location) else { return nil }
        let matches = candidates.filter { candidate in
            guard let range = candidate.range, range.start.line <= line, line <= range.end.line else { return false }
            return (line != range.start.line || range.start.utf16Column <= column)
                && (line != range.end.line || column < range.end.utf16Column)
        }
        return matches.count == 1 ? matches.first?.id : nil
    }

    private mutating func utf16Column(at location: SymbolLocation) -> Int? {
        if sourceCoordinates[location.path] == nil {
            let source = try? String(contentsOfFile: location.path, encoding: .utf8)
            let lines = source.map { text in
                text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map(IndexedLine.init)
            }
            sourceCoordinates[location.path] = .some(lines)
        }
        guard let cached = sourceCoordinates[location.path], let lines = cached,
              lines.indices.contains(location.line - 1)
        else { return nil }
        return lines[location.line - 1].utf16Column(forByteColumn: location.utf8Column - 1)
    }

    /// The internal nodes with a range whose path is the indexed file's, or a relative path it ends with. A relative
    /// path also reveals the directory that holds it.
    private mutating func nodes(inFile indexedPath: String) -> [CallGraphNode] {
        if let cached = nodesInFile[indexedPath] {
            return cached
        }
        let resolved = Self.resolvedPath(indexedPath)
        let inFile = internalNodes.filter { candidate in
            guard let path = candidate.path, candidate.range != nil else { return false }
            return resolvedPaths[candidate.id] == resolved || resolved.hasSuffix("/\(path)")
        }
        for path in inFile.compactMap(\.path) where resolved.hasSuffix("/\(path)") {
            roots.insert(String(resolved.dropLast(path.count + 1)))
        }
        nodesInFile[indexedPath] = inFile
        return inFile
    }
}

/// ASCII lines need no conversion table. For other lines, records the UTF-16 column at each UTF-8 scalar boundary.
private struct IndexedLine {
    private let byteCount: Int
    private let columns: [Int]?

    init(_ line: String.UnicodeScalarView.SubSequence) {
        if line.allSatisfy(\.isASCII) {
            byteCount = line.count
            columns = nil
            return
        }
        var mapping = [0]
        var utf16Column = 0
        for scalar in line {
            mapping.append(contentsOf: repeatElement(-1, count: scalar.utf8.count - 1))
            utf16Column += scalar.utf16.count
            mapping.append(utf16Column)
        }
        byteCount = mapping.count - 1
        columns = mapping
    }

    func utf16Column(forByteColumn column: Int) -> Int? {
        guard column <= byteCount else { return nil }
        let converted = columns?[column] ?? column
        return converted >= 0 ? converted : nil
    }
}
