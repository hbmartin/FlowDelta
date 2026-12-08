import FlowDeltaCore
import Foundation
import IndexStoreDB
import OSLog

/// Remaps a checkout path recorded by the compiler to the same sources at a local checkout.
public struct IndexStoreSourcePathMapping: Equatable, Sendable {
    public let indexedRoot: String
    public let localRoot: String

    public init?(indexedRoot: String, localRoot: String) {
        guard indexedRoot.hasPrefix("/"), localRoot.hasPrefix("/"),
              !indexedRoot.contains("\0"), !localRoot.contains("\0")
        else { return nil }
        self.indexedRoot = URL(fileURLWithPath: indexedRoot).standardized.path
        self.localRoot = URL(fileURLWithPath: localRoot).standardized.path
    }
}

public struct IndexStoreConfiguration: Equatable, Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "IndexStore")
    public static let storePathEnvironmentKey = "FLOWDELTA_INDEXSTORE_PATH"
    public static let databasePathEnvironmentKey = "FLOWDELTA_INDEXDATABASE_PATH"
    public static let libraryPathEnvironmentKey = "FLOWDELTA_LIBINDEXSTORE_PATH"
    public static let indexedSourceRootEnvironmentKey = "FLOWDELTA_INDEXED_SOURCE_ROOT"
    public static let localSourceRootEnvironmentKey = "FLOWDELTA_LOCAL_SOURCE_ROOT"

    public let storePath: String
    public let databasePath: String
    public let libraryPath: String
    public let sourcePathMapping: IndexStoreSourcePathMapping?

    public init(storePath: String, databasePath: String, libraryPath: String) {
        self.init(storePath: storePath, databasePath: databasePath, libraryPath: libraryPath, sourcePathMapping: nil)
    }

    public init(
        storePath: String, databasePath: String, libraryPath: String, sourcePathMapping: IndexStoreSourcePathMapping?
    ) {
        self.storePath = storePath
        self.databasePath = databasePath
        self.libraryPath = libraryPath
        self.sourcePathMapping = sourcePathMapping
    }

    public init?(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let storePath = environment[Self.storePathEnvironmentKey],
              let databasePath = environment[Self.databasePathEnvironmentKey],
              let libraryPath = environment[Self.libraryPathEnvironmentKey],
              !storePath.isEmpty,
              !databasePath.isEmpty,
              !libraryPath.isEmpty
        else { return nil }
        let indexed = environment[Self.indexedSourceRootEnvironmentKey]
        let local = environment[Self.localSourceRootEnvironmentKey]
        var mapping: IndexStoreSourcePathMapping?
        if indexed != nil || local != nil {
            guard let indexed, let local else {
                let missing = indexed == nil ? Self.indexedSourceRootEnvironmentKey : Self.localSourceRootEnvironmentKey
                Self.logger.warning("IndexStore source mapping also requires \(missing, privacy: .public) to be set")
                return nil
            }
            let invalid = [(Self.indexedSourceRootEnvironmentKey, indexed), (Self.localSourceRootEnvironmentKey, local)]
                .filter { !$0.1.hasPrefix("/") || $0.1.contains("\0") }
                .map(\.0)
            guard invalid.isEmpty else {
                let variables = invalid.joined(separator: ", ")
                Self.logger
                    .warning("IndexStore source mapping requires absolute paths for \(variables, privacy: .public)")
                return nil
            }
            mapping = IndexStoreSourcePathMapping(indexedRoot: indexed, localRoot: local)
        }
        self.init(
            storePath: storePath, databasePath: databasePath, libraryPath: libraryPath, sourcePathMapping: mapping
        )
    }
}

public final class IndexStoreCallGraphEnricher: CallGraphEnriching, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "IndexStore")
    private let database: IndexStoreDB
    private let library: IndexStoreLibrary?
    private let sourcePathMapping: IndexStoreSourcePathMapping?
    private let lock = NSLock()

    public init(database: IndexStoreDB) {
        self.database = database
        library = nil
        sourcePathMapping = nil
    }

    public convenience init(
        storePath: String,
        databasePath: String,
        libraryPath: String,
        readonly: Bool = false
    ) throws {
        try self.init(
            configuration: IndexStoreConfiguration(
                storePath: storePath, databasePath: databasePath, libraryPath: libraryPath
            ),
            readonly: readonly
        )
    }

    public init(configuration: IndexStoreConfiguration, readonly: Bool = false) throws {
        let libraryPath = configuration.libraryPath
        let library = try IndexStoreLibrary(dylibPath: libraryPath)
        self.library = library
        sourcePathMapping = configuration.sourcePathMapping
        let mapping = configuration.sourcePathMapping.map {
            PathMapping(original: $0.indexedRoot, replacement: $0.localRoot)
        }
        database = try IndexStoreDB(
            storePath: configuration.storePath,
            databasePath: configuration.databasePath,
            library: library,
            waitUntilDoneInitializing: true,
            readonly: readonly,
            prefixMappings: mapping.map { [$0] } ?? []
        )
    }

    /// Adds the calls that the index records in `sourceFiles` to `graph`, and corrects its edges.
    ///
    /// Each call's ends are found as `IndexStoreSymbolResolver` describes. A call is `.index` when neither end was
    /// matched only by name, whether its symbol's definition located an internal node or the end is external; one
    /// with an end matched only by name is `.name`. A callee's name matches a node in a test path only from a caller
    /// in a test path, judged by the caller's path below its repository: its node's, or else its file's. The calls
    /// merge into the graph as `IndexStoreCallMerge` describes: they confirm the edges they cover, and drop the edges
    /// they contradict.
    public func enrich(_ graph: CallGraph, sourceFiles: [String]) throws -> CallGraph {
        lock.lock()
        defer { lock.unlock() }
        let readable = sourceFiles.sorted().filter { FileManager.default.isReadableFile(atPath: $0) }
        let occurrences = readable.flatMap { database.symbolOccurrences(inFilePath: $0) }
        var resolver = IndexStoreSymbolResolver(
            graph: graph,
            sourcePathMapping: sourcePathMapping,
            sourceFiles: readable,
            sourceDefinitions: occurrences.filter {
                $0.roles.contains(.definition) || $0.roles.contains(.declaration)
            },
            definitions: { [database] usr in
                database.occurrences(ofUSR: usr, roles: .definition)
                    + database.occurrences(ofUSR: usr, roles: .declaration)
            }
        )
        let callOccurrences = occurrences.compactMap { occurrence -> (SymbolOccurrence, SymbolRelation)? in
            guard occurrence.roles.contains(.call), let caller = occurrence.relations.first(where: {
                $0.roles.contains(.calledBy) || $0.roles.contains(.containedBy)
            }) else { return nil }
            return (occurrence, caller)
        }
        resolver.corroborateDefinitions(of: callOccurrences.flatMap { [$0.0.symbol.usr, $0.1.symbol.usr] })
        var calls: [IndexedCall] = []
        var uncertainCalls: Set<IndexedNamedCall> = []
        for (occurrence, callerRelation) in callOccurrences {
            let filePath = resolver.path(ofIndexed: occurrence.location.path)
            guard let caller = resolver.match(callerRelation.symbol, readerPath: filePath) else { continue }
            let name = IndexStoreSymbolResolver.simpleName(occurrence.symbol.name)
            let readerPath = resolver.path(of: caller.id) ?? filePath
            guard let callee = resolver.match(
                occurrence.symbol, readerPath: readerPath, indexedReader: (occurrence.location.path, caller.id)
            ) else {
                uncertainCalls.insert(IndexedNamedCall(caller: caller.id, name: name))
                continue
            }
            guard caller.id != callee.id else { continue }
            calls.append(IndexedCall(
                caller: caller.id,
                callee: callee.id,
                resolution: caller.resolution == .index && callee.resolution == .index ? .index : .name,
                calleeName: name
            ))
        }
        let indexedEndpoints = Set(calls.flatMap { [$0.caller, $0.callee] })
        let enriched = IndexStoreCallMerge.merge(
            calls,
            into: graph,
            addedNodes: resolver.addedNodes.values.filter { indexedEndpoints.contains($0.id) },
            locatedNodes: resolver.locatedNodes,
            uncertainCalls: uncertainCalls
        )
        Self.logger.notice(
            "IndexStoreDB enriched call graph from \(sourceFiles.count) files to \(enriched.nodes.count) nodes and \(enriched.edges.count) edges"
        )
        return enriched
    }
}
