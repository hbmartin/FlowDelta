import FlowDeltaCore
import Foundation
import IndexStoreDB

/// Finds the call-graph node of an index-store symbol, and how it found it.
///
/// - A symbol defined inside an internal node is that node, found by `.index`. A definition lies inside a
///   node when its file is the node's and its line and column fall in the node's range. Implicit definitions, such
///   as a struct's synthesized `init()`, which the index places at the type's name, locate nothing. Definitions in
///   the analyzed source files are read up front; any other symbol's definitions are looked up when it is first met,
///   after `corroborateDefinitions(of:)` has let every called symbol's definitions vouch for their files.
///   For nested ranges the innermost declaration must agree with the symbol. Missing or ambiguous coordinates within
///   the analyzed source leave the existing edges in place.
/// - Otherwise the only internal node with the symbol's full name, or failing that its simple name, is found by
///   `.name`. Names match only internal nodes that no definition in the source files located, since a located node
///   is already known by its own symbol. Test-only candidates require a test reader or an exact definition
///   corroborating a standalone test helper. Absolute paths are classified relative to a supported source root.
/// - Any other symbol is an external node, found by `.index`: an existing one with the same full name, or a new one
///   for its USR.
struct IndexStoreSymbolResolver {
    struct Match: Equatable {
        let id: StableID
        let resolution: CallResolution
    }

    private enum DefinitionMatch {
        case node(StableID)
        case unmatched
        case uncertain
    }

    /// The internal nodes, in ID order.
    private let internalNodes: [CallGraphNode]
    private let internalByID: [StableID: CallGraphNode]
    private let absoluteNodes: [String: [CallGraphNode]]
    private let relativeNodes: [String: [CallGraphNode]]
    private let analyzedFiles: Set<String>
    private let localSourceRoots: Set<String>
    private let indexedSourceRoots: Set<String>
    private let sourcePathMapping: IndexStoreSourcePathMapping?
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
    private var ambiguousFiles: Set<String> = []
    private var uncertainFiles: Set<String> = []
    private var checkoutRootsByDirectory: [URL: URL?] = [:]
    // Only files supplied by the analyzer can establish a checkout or a root for a graph's relative paths.
    private var checkouts: Set<String> = []
    private var roots: Set<String> = []
    private var graphCheckouts: Set<String> = []
    private var standaloneRoots: Set<String> = []
    private var standaloneRoleRoot: String?
    private var witnessedPaths: [String: Set<String>] = [:]
    private var relativePaths: [String: String?] = [:]
    private var nodeOfUSR: [String: StableID] = [:]
    private var usrsWithoutNode: Set<String> = []
    private var usrsWithUnmatchedDefinition: Set<String> = []
    private var usrsWithUncertainDefinition: Set<String> = []
    private var definitionsByUSR: [String: [SymbolOccurrence]] = [:]
    private var sourceCoordinates: [String: [IndexedLine]?] = [:]

    /// A resolver for `graph`'s nodes, which locates the symbols of `sourceDefinitions`, the definition and
    /// declaration occurrences in the analyzed source files.
    init(
        graph: CallGraph,
        sourcePathMapping: IndexStoreSourcePathMapping?,
        sourceFiles: [String],
        sourceDefinitions: [SymbolOccurrence],
        definitions: @escaping (String) -> [SymbolOccurrence]
    ) {
        internalNodes = graph.nodes.filter { !$0.external }
        self.sourcePathMapping = sourcePathMapping
        localSourceRoots = Set(sourcePathMapping.map { [$0.localRoot, Self.resolvedPath($0.localRoot)] } ?? [])
        indexedSourceRoots = Set(sourcePathMapping.map { [$0.indexedRoot, Self.resolvedPath($0.indexedRoot)] } ?? [])
        internalByID = Dictionary(internalNodes.map { ($0.id, $0) }) { first, _ in first }
        let ranged = internalNodes.filter { $0.path != nil && $0.range != nil }
        absoluteNodes = Dictionary(grouping: ranged.filter { $0.path?.hasPrefix("/") == true }) {
            Self.resolvedPath($0.path ?? "")
        }
        relativeNodes = Dictionary(grouping: ranged.filter { $0.path?.hasPrefix("/") == false }) { $0.path ?? "" }
        analyzedFiles = Set(sourceFiles.map(Self.resolvedPath))
        externalByCanonicalName = Dictionary(grouping: graph.nodes.filter(\.external)) { Self.canonicalName($0.name) }
        self.definitions = definitions
        establishRoots(using: sourceDefinitions)
        for occurrence in sourceDefinitions where !occurrence.roles.contains(.implicit) {
            if case let .node(id) = node(for: occurrence) {
                nodeOfUSR[occurrence.symbol.usr] = id
                locatedNodes.insert(id)
            }
        }
        let unlocated = internalNodes.filter { !locatedNodes.contains($0.id) }
        unlocatedByCanonicalName = Dictionary(grouping: unlocated) { Self.canonicalName($0.name) }
        unlocatedBySimpleName = Dictionary(grouping: unlocated) { Self.simpleName($0.name) }
    }
}

extension IndexStoreSymbolResolver {
    /// The node of `symbol` as read from `readerPath`, whose test role decides which nodes its name can match: a path
    /// as `path(of:)` or `relativePath(ofIndexed:)` gives it. A reader whose path is unknown counts as production code.
    mutating func match(
        _ symbol: Symbol,
        readerPath: String?,
        indexedReader: (path: String, node: StableID)? = nil
    ) -> Match? {
        if let id = located(symbol.usr) {
            return Match(id: id, resolution: .index)
        }
        guard !usrsWithUncertainDefinition.contains(symbol.usr) else { return nil }
        let canonical = Self.canonicalName(symbol.name)
        let readerIsTest = readerPath.map(SourcePathRole.isTest) ?? false
        let hasUnmatchedDefinition = usrsWithUnmatchedDefinition.contains(symbol.usr)
        let testDefinitions = if !readerIsTest, let indexedReader,
                                 internalByID[indexedReader.node]?.path.map({ !$0.hasPrefix("/") }) != true
        {
            corroboratedTestFiles(for: symbol.usr, reader: indexedReader.path)
        } else {
            Set<String>()
        }
        if let id = only(
            unlocatedByCanonicalName[canonical],
            readerIsTest: readerIsTest,
            needsUnlocatedNode: hasUnmatchedDefinition,
            corroboratedTestFiles: testDefinitions,
            indexedReaderPath: indexedReader?.path
        ) ?? only(
            unlocatedBySimpleName[Self.simpleName(symbol.name)],
            readerIsTest: readerIsTest,
            needsUnlocatedNode: hasUnmatchedDefinition,
            corroboratedTestFiles: testDefinitions,
            indexedReaderPath: indexedReader?.path
        ) {
            return Match(id: id, resolution: .name)
        }
        return Match(id: external(symbol, canonical: canonical), resolution: .index)
    }

    /// The path used to decide whether an internal caller can see test declarations.
    mutating func path(of id: StableID) -> String? {
        guard let path = internalByID[id]?.path else { return nil }
        return rolePath(path)
    }

    mutating func path(ofIndexed path: String) -> String? {
        rolePath(path)
    }

    /// Absolute paths with no supported normalization have an unknown role.
    private mutating func rolePath(_ path: String) -> String? {
        path.hasPrefix("/") ? relativePath(ofIndexed: path) : path
    }

    /// Lets the definitions of these symbols vouch for the graph paths of files outside the analyzed ones before any
    /// symbol is matched, so that no match depends on the order in which calls are met.
    mutating func corroborateDefinitions(of usrs: some Sequence<String>) {
        guard !standaloneRoots.isEmpty else { return }
        for usr in Set(usrs) where nodeOfUSR[usr] == nil {
            for occurrence in definitionOccurrences(usr) where !occurrence.roles.contains(.implicit) {
                corroborateStandaloneDefinition(occurrence)
            }
        }
    }

    /// A symbol's definition and declaration occurrences, looked up once.
    private mutating func definitionOccurrences(_ usr: String) -> [SymbolOccurrence] {
        if let cached = definitionsByUSR[usr] {
            return cached
        }
        let found = definitions(usr)
        definitionsByUSR[usr] = found
        return found
    }

    /// The indexed file's relative graph path, then its path below its local checkout, an explicit source mapping,
    /// an inferred graph root, or the common directory of the analyzed standalone sources.
    ///
    /// An indexed path is absolute, and the directories above the repository say nothing about its test role.
    mutating func relativePath(ofIndexed indexedPath: String) -> String? {
        if let cached = relativePaths[indexedPath] {
            return cached
        }
        let local = Self.resolvedPath(localPath(for: indexedPath))
        let relative = confirmedRolePath(of: indexedPath, local: local)
            ?? standaloneRoleRoot.flatMap { Self.relative(local, below: [$0]) }
        relativePaths[indexedPath] = .some(relative)
        return relative
    }

    private mutating func confirmedRolePath(of indexed: String, local: String) -> String? {
        nodes(inFile: indexed).compactMap(\.path).first { !$0.hasPrefix("/") }
            ?? checkoutRelativePath(local) ?? mappedRelativePath(indexed)
            ?? Self.relative(local, below: roots)
    }

    /// If normalization hid a test directory, a definition in that same directory can vouch for an exact candidate.
    private mutating func corroboratedTestFiles(for usr: String, reader indexed: String) -> Set<String> {
        guard standaloneRoleRoot != nil else { return [] }
        let reader = Self.resolvedPath(localPath(for: indexed))
        guard analyzedFiles.contains(reader), let test = Self.testDirectory(containing: reader),
              confirmedRolePath(of: indexed, local: reader) == nil
        else { return [] }
        return Set(definitionOccurrences(usr).compactMap { occurrence -> String? in
            guard occurrence.roles.contains(.definition), !occurrence.roles.contains(.implicit) else { return nil }
            let path = Self.resolvedPath(localPath(for: occurrence.location.path))
            guard let other = Self.testDirectory(containing: path) else { return nil }
            let sameParent = (other as NSString).deletingLastPathComponent == (test as NSString)
                .deletingLastPathComponent
            return other == test || sameParent ? path : nil
        })
    }

    private static func testDirectory(containing path: String) -> String? {
        var directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        while directory.path != "/" {
            if isTestDirectory(directory) {
                return directory.path
            }
            directory.deleteLastPathComponent()
        }
        return nil
    }

    private static func isTestDirectory(_ directory: URL) -> Bool {
        SourcePathRole.isTest(directory.lastPathComponent + "/Source.swift")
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

    private func mappedRelativePath(_ indexedPath: String) -> String? {
        guard !localSourceRoots.isEmpty else { return nil }
        return Self.relativeSource(indexedPath, below: localSourceRoots)
            ?? Self.relativeSource(indexedPath, below: indexedSourceRoots)
    }

    private static func relativeSource(_ path: String, below roots: Set<String>) -> String? {
        let lexical = URL(fileURLWithPath: path).standardized
        if let relative = Self.relative(Self.resolvedPath(path), below: roots)
            ?? Self.relative(lexical.path, below: roots)
        {
            return relative
        }
        // Foundation can only resolve a symlink through the part of a path that still exists.
        var ancestor = lexical
        var suffix: [String] = []
        while ancestor.path != "/", !FileManager.default.fileExists(atPath: ancestor.path) {
            suffix.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        guard !suffix.isEmpty else { return nil }
        let prefix = Self.resolvedPath(ancestor.path)
        let resolved = URL(fileURLWithPath: prefix).appendingPathComponent(suffix.reversed().joined(separator: "/"))
        return Self.relative(resolved.path, below: roots)
    }

    private func localPath(for indexedPath: String) -> String {
        guard let sourcePathMapping, Self.relativeSource(indexedPath, below: localSourceRoots) == nil,
              let relative = Self.relativeSource(indexedPath, below: indexedSourceRoots)
        else { return indexedPath }
        return URL(fileURLWithPath: sourcePathMapping.localRoot).appendingPathComponent(relative).path
    }

    /// The path below the deepest of `roots` that holds it, or nil when none does.
    private static func relative(_ path: String, below roots: Set<String>) -> String? {
        let prefixes = roots.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        let prefix = prefixes.filter { path.hasPrefix($0) }.max { ($0.count, $0) < ($1.count, $1) }
        return prefix.map { String(path.dropFirst($0.count)) }
    }

    /// The internal node an explicit definition of `usr` lies inside, looking the definitions up once per USR.
    private mutating func located(_ usr: String) -> StableID? {
        if let id = nodeOfUSR[usr] {
            return id
        }
        guard !usrsWithoutNode.contains(usr) else { return nil }
        for occurrence in definitionOccurrences(usr) where !occurrence.roles.contains(.implicit) {
            switch node(for: occurrence) {
            case let .node(id):
                nodeOfUSR[usr] = id
                locatedNodes.insert(id)
                return id
            case .uncertain:
                usrsWithUncertainDefinition.insert(usr)
            case .unmatched:
                usrsWithUnmatchedDefinition.insert(usr)
            }
        }
        usrsWithoutNode.insert(usr)
        return nil
    }

    /// The only candidate the reader can see, or nil when it sees none or several. A candidate's test role is judged
    /// as the reader's is.
    private mutating func only(
        _ candidates: [CallGraphNode]?,
        readerIsTest: Bool,
        needsUnlocatedNode: Bool,
        corroboratedTestFiles: Set<String>,
        indexedReaderPath: String?
    ) -> StableID? {
        var match: StableID?
        for candidate in candidates ?? [] {
            guard !needsUnlocatedNode || candidate.path == nil || candidate.range == nil else { continue }
            if !readerIsTest, let path = candidate.path,
               isTestCandidate(path, reader: indexedReaderPath),
               !(path.hasPrefix("/") && corroboratedTestFiles.contains(Self.resolvedPath(localPath(for: path))))
            {
                continue
            }
            guard match == nil else { return nil }
            match = candidate.id
        }
        return match
    }

    private mutating func isTestCandidate(_ path: String, reader: String?) -> Bool {
        if let role = rolePath(path) {
            return SourcePathRole.isTest(role)
        }
        if let name = path.split(separator: "/").last, SourcePathRole.isTest(String(name)) {
            return true
        }
        guard let reader else { return false }
        let local = Self.resolvedPath(localPath(for: path))
        let source = Self.resolvedPath(localPath(for: reader))
        guard let common = Self.commonSourceDirectory([local, source]),
              let relative = Self.relative(local, below: [common]) else { return false }
        return SourcePathRole.isTest(relative)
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
    private mutating func node(for occurrence: SymbolOccurrence) -> DefinitionMatch {
        let location = occurrence.location
        corroborateStandaloneDefinition(occurrence)
        let candidates = nodes(inFile: location.path)
        if ambiguousFiles.contains(location.path) || uncertainFiles.contains(location.path) {
            return .uncertain
        }
        guard !candidates.isEmpty else { return .unmatched }
        guard location.line > 0, location.utf8Column > 0, let column = utf16Column(at: location) else {
            return .uncertain
        }
        let matches = candidates.filter { Self.contains(location.line - 1, column: column, in: $0) }
        if matches.count == 1, let only = matches.first {
            return .node(only.id)
        }
        guard !matches.isEmpty else { return .unmatched }
        let symbolName = Self.simpleName(occurrence.symbol.name)
        let innermost = matches.filter { candidate in
            guard Self.simpleName(candidate.name) == symbolName, let range = candidate.range else { return false }
            return matches.allSatisfy { outer in
                guard candidate.id != outer.id else { return true }
                guard let outerRange = outer.range else { return false }
                return range != outerRange && outerRange.start <= range.start && range.end <= outerRange.end
            }
        }
        guard innermost.count == 1, let only = innermost.first else { return .uncertain }
        return .node(only.id)
    }

    private mutating func utf16Column(at location: SymbolLocation) -> Int? {
        if sourceCoordinates[location.path] == nil {
            let source = try? String(contentsOfFile: localPath(for: location.path), encoding: .utf8)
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

    private static func contains(_ line: Int, column: Int, in candidate: CallGraphNode) -> Bool {
        guard let range = candidate.range, range.start.line <= line, line <= range.end.line else { return false }
        return (line != range.start.line || range.start.utf16Column <= column)
            && (line != range.end.line || column < range.end.utf16Column)
    }

    private mutating func establishRoots(using definitions: [SymbolOccurrence]) {
        var standalone: [String] = []
        for path in analyzedFiles {
            if let checkout = checkout(containing: path) {
                checkouts.insert(checkout)
            } else {
                standalone.append(path)
            }
        }
        standaloneRoleRoot = Self.commonSourceDirectory(standalone)
        var rootEvidence: [String: Set<String>] = [:]
        for definition in definitions where !definition.roles.contains(.implicit) {
            let location = definition.location
            let path = Self.resolvedPath(localPath(for: location.path))
            guard analyzedFiles.contains(path), location.line > 0, location.utf8Column > 0 else { continue }
            let mapped = mappedRelativePath(location.path)
            let suffixes = graphSuffixes(of: path).filter { matchesMapping($0, relative: mapped) }
            guard !suffixes.isEmpty, let column = utf16Column(at: location) else { continue }
            let name = Self.simpleName(definition.symbol.name)
            for spelling in suffixes where relativeNodes[spelling, default: []].contains(where: {
                Self.simpleName($0.name) == name && Self.contains(location.line - 1, column: column, in: $0)
            }) {
                witnessedPaths[path, default: []].insert(spelling)
            }
        }
        for (path, spellings) in witnessedPaths {
            if let checkout = checkout(containing: path),
               Self.relative(path, below: [checkout]).map(spellings.contains) == true
            {
                graphCheckouts.insert(checkout)
            }
            guard spellings.count == 1, let spelling = spellings.first else { continue }
            let root = String(path.dropLast(spelling.count + 1))
            rootEvidence[root, default: []].insert(path)
            if checkout(containing: path) == nil {
                standaloneRoots.insert(root)
            }
        }
        roots = Set(rootEvidence.compactMap { root, files in files.count > 1 ? root : nil })
    }

    private static func commonSourceDirectory(_ paths: [String]) -> String? {
        guard let first = paths.first else { return nil }
        var prefix = first.split(separator: "/").dropLast()
        for path in paths.dropFirst() {
            let directory = path.split(separator: "/").dropLast()
            prefix = prefix.prefix(zip(prefix, directory).prefix(while: { $0.0 == $0.1 }).count)
        }
        return prefix.isEmpty ? nil : "/" + prefix.joined(separator: "/")
    }

    private mutating func corroborateStandaloneDefinition(_ occurrence: SymbolOccurrence) {
        let location = occurrence.location
        let path = Self.resolvedPath(localPath(for: location.path))
        guard witnessedPaths[path] == nil, !standaloneRoots.isEmpty, checkout(containing: path) == nil,
              mappedRelativePath(location.path) == nil, location.line > 0, location.utf8Column > 0
        else { return }
        let suffixes = graphSuffixes(of: path)
        guard suffixes.count == 1, let spelling = suffixes.first,
              standaloneRoots.contains(String(path.dropLast(spelling.count + 1))),
              let column = utf16Column(at: location),
              relativeNodes[spelling, default: []].contains(where: {
                  Self.simpleName($0.name) == Self.simpleName(occurrence.symbol.name)
                      && Self.contains(location.line - 1, column: column, in: $0)
              })
        else { return }
        witnessedPaths[path] = [spelling]
        nodesInFile[location.path] = nil
        uncertainFiles.remove(location.path)
    }

    private mutating func checkout(containing path: String) -> String? {
        checkoutRoot(from: URL(fileURLWithPath: path).deletingLastPathComponent())?.path
    }

    private mutating func checkoutRelativePath(_ path: String) -> String? {
        guard let checkout = checkout(containing: path) else { return nil }
        return Self.relative(path, below: [checkout])
    }

    /// Graph paths that match a complete component suffix of the absolute source path.
    private func graphSuffixes(of path: String) -> [String] {
        path.indices.filter { path[$0] == "/" }.compactMap { index in
            let suffix = String(path[path.index(after: index)...])
            return relativeNodes[suffix] == nil ? nil : suffix
        }
    }

    private func matchesMapping(_ path: String, relative: String?) -> Bool {
        guard let relative else { return sourcePathMapping == nil }
        return path == relative || path.hasSuffix("/" + relative)
    }

    /// Finds the checkout containing a local source. A worktree's .git file is a checkout marker too.
    private mutating func checkoutRoot(from startingDirectory: URL) -> URL? {
        var directory = startingDirectory.standardizedFileURL
        var visited: [URL] = []
        var root: URL?
        while directory.path != "/" {
            if let cached = checkoutRootsByDirectory[directory] {
                root = cached
                break
            }
            visited.append(directory)
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) {
                root = directory
                break
            }
            directory.deleteLastPathComponent()
        }
        for directory in visited {
            checkoutRootsByDirectory[directory] = .some(root)
        }
        return root
    }

    /// The ranged internal nodes whose graph paths identify the indexed file.
    private mutating func nodes(inFile indexedPath: String) -> [CallGraphNode] {
        if let cached = nodesInFile[indexedPath] {
            return cached
        }
        let resolved = Self.resolvedPath(indexedPath)
        let resolvedLocal = Self.resolvedPath(localPath(for: indexedPath))
        let exact = (absoluteNodes[resolved] ?? []) +
            (resolvedLocal == resolved ? [] : absoluteNodes[resolvedLocal] ?? [])
        if !exact.isEmpty {
            let matches = Set(exact.compactMap(\.path)).count == 1 ? exact : []
            if matches.isEmpty {
                ambiguousFiles.insert(indexedPath)
            }
            nodesInFile[indexedPath] = matches
            return matches
        }

        let suffixes = graphSuffixes(of: resolvedLocal)
        let mapped = mappedRelativePath(indexedPath)
        let eligible = suffixes.filter { matchesMapping($0, relative: mapped) }
        let checkout = checkout(containing: resolvedLocal)
        if let checkout, !checkouts.contains(checkout), mapped == nil {
            nodesInFile[indexedPath] = []
            return []
        }
        let (paths, hasGraphRoot) = matchingPaths(
            from: eligible, local: resolvedLocal, checkout: checkout, mapped: mapped != nil
        )
        guard paths.count == 1, let path = paths.first else {
            if paths.count > 1 {
                ambiguousFiles.insert(indexedPath)
            } else if !eligible.isEmpty,
                      !FileManager.default.isReadableFile(atPath: resolvedLocal)
                      || !hasGraphRoot
            {
                uncertainFiles.insert(indexedPath)
            }
            nodesInFile[indexedPath] = []
            return []
        }
        let matches = relativeNodes[path] ?? []
        nodesInFile[indexedPath] = matches
        return matches
    }

    private func matchingPaths(
        from eligible: [String], local: String, checkout: String?, mapped: Bool
    ) -> (paths: [String], hasGraphRoot: Bool) {
        let checkoutPath = checkout.flatMap { Self.relative(local, below: [$0]) }
        let inferred = Set(roots.compactMap { root -> String? in
            if let checkout, root != checkout, !root.hasPrefix(checkout + "/") {
                return nil
            }
            return Self.relative(local, below: [root])
        })
        let paths: [String] = if let checkoutPath, eligible.contains(checkoutPath) {
            [checkoutPath]
        } else if let checkout, graphCheckouts.contains(checkout) {
            []
        } else if mapped {
            eligible
        } else if !inferred.isEmpty {
            eligible.filter(inferred.contains)
        } else if checkout == nil, eligible.count == 1 {
            eligible.filter { witnessedPaths[local]?.contains($0) == true }
        } else {
            []
        }

        return (paths, mapped || !inferred.isEmpty || checkout.map(graphCheckouts.contains) == true)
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
