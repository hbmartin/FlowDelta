import CryptoKit
import FlowDeltaCore
import FlowDeltaParse
import Foundation
import OSLog
import Synchronization

struct TypeScopeInputs {
    static let logger = Logger(subsystem: "com.flowdelta", category: "Concerns")

    struct Request {
        let snapshot: SourceSnapshot
        let bodies: Set<StableID>

        func collect(in root: SyntaxNode) -> TypeScopeFacts {
            TypeScopeFacts(in: root, language: snapshot.language, requestedBodies: bodies)
        }
    }

    let requests: [String: Request]

    init(files: [FileFlowDelta], swiftExtensionsOnly: Bool = false) {
        requests = files.reduce(into: [:]) { requests, file in
            guard let snapshot = file.comparison.new, TypeParameterScope.supports(snapshot.language) else { return }
            let targets = file.entityChanges.filter { $0.kind != .unchanged }.compactMap(\.new)
            let bodies = Self.requestedBodies(targets, in: file, swiftExtensionsOnly: swiftExtensionsOnly)
            if !bodies.isEmpty {
                let previous = requests[snapshot.path]?.bodies ?? []
                requests[snapshot.path] = Request(snapshot: snapshot, bodies: bodies.union(previous))
            }
        }
    }

    func resolve(using resolver: inout SwiftExtensionScopes) -> ConcernTypeScopes {
        requests.reduce(into: [:]) { resolved, entry in
            let (path, request) = entry
            let scopes = resolver.files[path]?.bodies ?? [:]
            if scopes.count < request.bodies.count {
                Self.logger.debug(
                    "Type scope unavailable for \(request.bodies.count - scopes.count) declarations in \(Self.logPath(path), privacy: .public)"
                )
            }
            resolved[path] = Dictionary(uniqueKeysWithValues: scopes.map { id, scope in
                (id.rawValue, resolver.parameters(for: scope, in: path).sorted())
            })
        }
    }

    static func logFailure(_ error: any Error, path: String) {
        let path = logPath(path)
        if let error = error as? SourceSyntaxParserError {
            logger
                .warning(
                    "Could not parse \(path, privacy: .public) for type scopes: \(String(describing: error), privacy: .public)"
                )
        } else {
            logger
                .warning(
                    "Could not parse \(path, privacy: .public) for type scopes: \(String(describing: error), privacy: .private)"
                )
        }
    }

    private static func requestedBodies(
        _ targets: [SourceEntity], in file: FileFlowDelta, swiftExtensionsOnly: Bool
    ) -> Set<StableID> {
        guard swiftExtensionsOnly else { return Set(targets.map(\.body.id)) }
        guard file.comparison.new?.language == .swift else { return [] }
        let extensions = file.entityChanges.compactMap(\.new).filter { $0.kind == .typeExtension }
        return Set(targets.filter { target in
            extensions.contains { $0.range.start <= target.range.start && target.range.end <= $0.range.end }
        }.map(\.body.id))
    }

    static func logPath(_ path: String) -> String {
        path.hasPrefix("/") ? (path as NSString).lastPathComponent : path
    }
}

/// Bounded reuse of syntax-independent facts across legacy reports.
final class TypeScopeCache: Sendable {
    private let storage = Mutex(Storage())
    private let parse: @Sendable (SourceSnapshot) throws -> SyntaxTree
    private let maximumEntries: Int
    private let maximumCost: Int

    init(
        maximumEntries: Int = 1000,
        maximumCost: Int = 8 * 1024 * 1024,
        parse: @escaping @Sendable (SourceSnapshot) throws -> SyntaxTree
    ) {
        self.parse = parse
        self.maximumEntries = maximumEntries
        self.maximumCost = maximumCost
    }

    func resolve(_ inputs: TypeScopeInputs, retaining stored: ConcernTypeScopes? = nil) -> ConcernTypeScopes {
        let requests = inputs.requests.values.map { (key: Key($0), request: $0) }
        var files: [String: TypeScopeFacts] = [:]
        var misses: [(Key, TypeScopeInputs.Request)] = []
        // Capture the hits before inserting misses can evict them.
        for (key, request) in requests {
            if let cached = storage.withLock({ $0.access(key) }) {
                files[key.path] = cached.facts
            } else {
                misses.append((key, request))
            }
        }
        for (key, request) in misses {
            files[key.path] = parseFacts(for: request, key: key)
        }
        var resolver = SwiftExtensionScopes(files: files)
        let recovered = inputs.resolve(using: &resolver)
        guard let stored else { return recovered }
        var result = stored
        for (key, request) in requests {
            var retained = 0
            for body in request.bodies {
                if let scope = recovered[key.path]?[body.rawValue] {
                    result[key.path, default: [:]][body.rawValue] = scope
                } else if stored[key.path]?[body.rawValue] != nil {
                    retained += 1
                }
            }
            if retained > 0 {
                let level = storage.withLock { $0.fallbackLogLevel(for: key) }
                TypeScopeInputs.logger.log(
                    level: level,
                    "Kept \(retained) saved type scopes in \(TypeScopeInputs.logPath(key.path), privacy: .public) after legacy recovery could not verify them"
                )
            }
        }
        return result
    }

    private func parseFacts(for request: TypeScopeInputs.Request, key: Key) -> TypeScopeFacts? {
        let facts: TypeScopeFacts?
        do {
            facts = try request.collect(in: parse(request.snapshot).root)
        } catch is CancellationError {
            return nil
        } catch {
            TypeScopeInputs.logFailure(error, path: request.snapshot.path)
            // These failures recur for the same request with a fixed parser and limits.
            switch error as? SourceSyntaxParserError {
            case .nodeLimitExceeded?, .languageMismatch?:
                facts = nil
            default:
                return nil
            }
        }
        let cost = key.estimatedCost + (facts?.estimatedCost ?? 0)
        if maximumEntries > 0, cost <= maximumCost {
            let limits = (entries: maximumEntries, cost: maximumCost)
            storage.withLock { $0.insert(key, facts: facts, cost: cost, limits: limits) }
        }
        return facts
    }

    private struct Key: Hashable {
        let path: String
        let language: SourceLanguage
        let digest: SHA256.Digest
        let bodies: Set<StableID>

        init(_ request: TypeScopeInputs.Request) {
            path = request.snapshot.path
            language = request.snapshot.language
            digest = SHA256.hash(data: Data(request.snapshot.text.utf8))
            bodies = request.bodies
        }

        var estimatedCost: Int {
            bodies.reduce(128 + path.utf8.count) { $0 + 32 + $1.rawValue.utf8.count }
        }
    }

    private struct Entry {
        let facts: TypeScopeFacts?
        let cost: Int
        var generation: UInt64
    }

    private struct Fallback: Equatable {
        let path: String
        let digest: SHA256.Digest
    }

    private struct Storage {
        private var entries: [Key: Entry] = [:]
        private var cost = 0
        private var generation: UInt64 = 0
        private var recentFallbacks: [Fallback] = []

        mutating func fallbackLogLevel(for key: Key) -> OSLogType {
            // Share a notice across requests for the same source, even after parse cache eviction.
            let fallback = Fallback(path: key.path, digest: key.digest)
            if recentFallbacks.contains(fallback) {
                return .debug
            }
            if recentFallbacks.count == 256 {
                recentFallbacks.removeFirst()
            }
            recentFallbacks.append(fallback)
            return .default
        }

        mutating func access(_ key: Key) -> Entry? {
            guard var entry = entries[key] else { return nil }
            generation &+= 1
            entry.generation = generation
            entries[key] = entry
            return entry
        }

        mutating func insert(
            _ key: Key,
            facts: TypeScopeFacts?,
            cost addedCost: Int,
            limits: (entries: Int, cost: Int)
        ) {
            if access(key) != nil {
                return
            }
            while entries.count >= limits.entries || cost + addedCost > limits.cost {
                guard let oldest = entries.min(by: { $0.value.generation < $1.value.generation })?.key,
                      let removed = entries.removeValue(forKey: oldest)
                else { break }
                cost -= removed.cost
            }
            generation &+= 1
            entries[key] = Entry(facts: facts, cost: addedCost, generation: generation)
            cost += addedCost
        }
    }
}
