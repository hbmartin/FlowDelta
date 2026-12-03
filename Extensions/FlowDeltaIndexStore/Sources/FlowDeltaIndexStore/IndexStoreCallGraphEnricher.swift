import FlowDeltaCore
import Foundation
import IndexStoreDB
import OSLog

public struct IndexStoreConfiguration: Equatable, Sendable {
    public static let storePathEnvironmentKey = "FLOWDELTA_INDEXSTORE_PATH"
    public static let databasePathEnvironmentKey = "FLOWDELTA_INDEXDATABASE_PATH"
    public static let libraryPathEnvironmentKey = "FLOWDELTA_LIBINDEXSTORE_PATH"

    public let storePath: String
    public let databasePath: String
    public let libraryPath: String

    public init(storePath: String, databasePath: String, libraryPath: String) {
        self.storePath = storePath
        self.databasePath = databasePath
        self.libraryPath = libraryPath
    }

    public init?(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let storePath = environment[Self.storePathEnvironmentKey],
              let databasePath = environment[Self.databasePathEnvironmentKey],
              let libraryPath = environment[Self.libraryPathEnvironmentKey],
              !storePath.isEmpty,
              !databasePath.isEmpty,
              !libraryPath.isEmpty
        else { return nil }
        self.init(storePath: storePath, databasePath: databasePath, libraryPath: libraryPath)
    }
}

public final class IndexStoreCallGraphEnricher: CallGraphEnriching, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "IndexStore")
    private let database: IndexStoreDB
    private let library: IndexStoreLibrary?
    private let lock = NSLock()

    public init(database: IndexStoreDB) {
        self.database = database
        library = nil
    }

    public init(
        storePath: String,
        databasePath: String,
        libraryPath: String,
        readonly: Bool = false
    ) throws {
        let library = try IndexStoreLibrary(dylibPath: libraryPath)
        self.library = library
        database = try IndexStoreDB(
            storePath: storePath,
            databasePath: databasePath,
            library: library,
            waitUntilDoneInitializing: true,
            readonly: readonly
        )
    }

    public convenience init(configuration: IndexStoreConfiguration, readonly: Bool = false) throws {
        try self.init(
            storePath: configuration.storePath,
            databasePath: configuration.databasePath,
            libraryPath: configuration.libraryPath,
            readonly: readonly
        )
    }

    /// Adds the calls that the index records in `sourceFiles` to `graph`, and corrects its edges.
    ///
    /// Each call's ends are found as `IndexStoreSymbolResolver` describes. A call is `.index` when neither end was
    /// matched only by name, whether its symbol's definition located an internal node or the end is external; one
    /// with an end matched only by name is `.name`. A callee's name matches a node in a test path only from a caller
    /// in a test path, judged by the caller's repository-relative path: its node's, or else its file's. The calls
    /// merge into the graph as `IndexStoreCallMerge` describes: they confirm the edges they cover, and drop the edges
    /// they contradict.
    public func enrich(_ graph: CallGraph, sourceFiles: [String]) throws -> CallGraph {
        lock.lock()
        defer { lock.unlock() }
        let occurrences = sourceFiles.sorted().flatMap { database.symbolOccurrences(inFilePath: $0) }
        var resolver = IndexStoreSymbolResolver(
            graph: graph,
            sourceDefinitions: occurrences.filter {
                $0.roles.contains(.definition) || $0.roles.contains(.declaration)
            },
            definitions: { [database] usr in
                database.occurrences(ofUSR: usr, roles: .definition)
                    + database.occurrences(ofUSR: usr, roles: .declaration)
            }
        )
        var calls: [IndexedCall] = []
        for occurrence in occurrences where occurrence.roles.contains(.call) {
            guard let callerRelation = occurrence.relations.first(where: {
                $0.roles.contains(.calledBy) || $0.roles.contains(.containedBy)
            }) else { continue }
            let filePath = resolver.relativePath(ofIndexed: occurrence.location.path)
            let caller = resolver.match(callerRelation.symbol, readerPath: filePath)
            let callee = resolver.match(occurrence.symbol, readerPath: resolver.path(of: caller.id) ?? filePath)
            guard caller.id != callee.id else { continue }
            calls.append(IndexedCall(
                caller: caller.id,
                callee: callee.id,
                resolution: caller.resolution == .index && callee.resolution == .index ? .index : .name,
                calleeName: IndexStoreSymbolResolver.simpleName(occurrence.symbol.name)
            ))
        }
        let enriched = IndexStoreCallMerge.merge(
            calls,
            into: graph,
            addedNodes: Array(resolver.addedNodes.values),
            locatedNodes: resolver.locatedNodes
        )
        Self.logger.notice(
            "IndexStoreDB enriched call graph from \(sourceFiles.count) files to \(enriched.nodes.count) nodes and \(enriched.edges.count) edges"
        )
        return enriched
    }
}
