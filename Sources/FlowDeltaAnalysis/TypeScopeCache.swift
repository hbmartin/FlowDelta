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

    func resolve(using resolver: inout SwiftExtensionScopes, cancelledPaths: Set<String> = []) -> ConcernTypeScopes {
        requests.reduce(into: [:]) { resolved, entry in
            let (path, request) = entry
            let scopes = resolver.files[path]?.bodies ?? [:]
            if scopes.count < request.bodies.count, !cancelledPaths.contains(path) {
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
        if error is SourceSyntaxParserError || error is BundledGrammarSetupError {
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
    enum FallbackDiagnostic: Equatable, Sendable {
        case file(path: String, declarations: Int)
        case summary(files: Int, declarations: Int)

        var message: String {
            let declarations: Int
            let location: String
            switch self {
            case let .file(path, count):
                declarations = count
                location = "in \(TypeScopeInputs.logPath(path))"
            case let .summary(files, count):
                declarations = count
                let noun = files == 1 ? "file" : "files"
                location = "across \(files) \(noun)"
            }
            let noun = declarations == 1 ? "scope" : "scopes"
            let pronoun = declarations == 1 ? "it" : "them"
            return "Kept \(declarations) saved type \(noun) \(location) after legacy recovery could not verify \(pronoun)"
        }
    }

    private let storage = Mutex(Storage())
    private let parse: @Sendable (SourceSnapshot) throws -> SyntaxTree
    private let reportFallback: @Sendable (FallbackDiagnostic) -> Void
    private let maximumEntries: Int
    private let maximumCost: Int

    init(
        maximumEntries: Int = 1000,
        maximumCost: Int = 8 * 1024 * 1024,
        reportFallback: @escaping @Sendable (FallbackDiagnostic) -> Void = TypeScopeCache.logFallback,
        parse: @escaping @Sendable (SourceSnapshot) throws -> SyntaxTree
    ) {
        self.parse = parse
        self.reportFallback = reportFallback
        self.maximumEntries = maximumEntries
        self.maximumCost = maximumCost
    }

    func resolve(_ inputs: TypeScopeInputs, retaining stored: ConcernTypeScopes? = nil) throws -> ConcernTypeScopes {
        try Task.checkCancellation()
        var files: [String: TypeScopeFacts] = [:]
        var misses: [(Key, TypeScopeInputs.Request)] = []
        // Capture the hits before inserting misses can evict them.
        for (path, request) in inputs.requests {
            try Task.checkCancellation()
            let key = Key(request)
            if let cached = storage.withLock({ $0.access(key) }) {
                files[path] = cached.facts
            } else {
                misses.append((key, request))
            }
        }
        var cancelledPaths: Set<String> = []
        for (key, request) in misses {
            try Task.checkCancellation()
            switch try parseFacts(for: request, key: key) {
            case let .completed(facts):
                files[key.path] = facts
            case .cancelled:
                cancelledPaths.insert(key.path)
            }
        }
        try Task.checkCancellation()
        var resolver = SwiftExtensionScopes(files: files)
        let recovered = inputs.resolve(using: &resolver, cancelledPaths: cancelledPaths)
        try Task.checkCancellation()
        guard let stored else { return recovered }
        return try mergeRecovered(recovered, into: stored, for: inputs, cancelledPaths: cancelledPaths)
    }

    func mergeRecovered(
        _ recovered: ConcernTypeScopes,
        into stored: ConcernTypeScopes,
        for inputs: TypeScopeInputs,
        cancelledPaths: Set<String>,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws -> ConcernTypeScopes {
        var result = stored
        var diagnostics: [FallbackDiagnostic] = []
        var retainedDeclarations = 0
        for (path, request) in inputs.requests where !cancelledPaths.contains(path) {
            try checkCancellation()
            var retained = 0
            for body in request.bodies {
                if let scope = recovered[path]?[body.rawValue] {
                    result[path, default: [:]][body.rawValue] = scope
                } else if stored[path]?[body.rawValue] != nil {
                    retained += 1
                }
            }
            if retained > 0 {
                retainedDeclarations += retained
                diagnostics.append(.file(path: path, declarations: retained))
            }
        }
        try checkCancellation()
        if !diagnostics.isEmpty {
            let affectedFiles = diagnostics.count
            diagnostics.append(.summary(files: affectedFiles, declarations: retainedDeclarations))
            diagnostics.forEach(reportFallback)
        }
        return result
    }

    private static func logFallback(_ diagnostic: FallbackDiagnostic) {
        switch diagnostic {
        case .file:
            TypeScopeInputs.logger.debug("\(diagnostic.message, privacy: .public)")
        case .summary:
            TypeScopeInputs.logger.notice("\(diagnostic.message, privacy: .public)")
        }
    }

    private enum ParseOutcome {
        case completed(TypeScopeFacts?)
        case cancelled
    }

    private func parseFacts(for request: TypeScopeInputs.Request, key: Key) throws -> ParseOutcome {
        let facts: TypeScopeFacts?
        do {
            let tree = try parse(request.snapshot)
            try Task.checkCancellation()
            let collected = request.collect(in: tree.root)
            try Task.checkCancellation()
            facts = collected
        } catch {
            try Task.checkCancellation()
            if error is CancellationError {
                return .cancelled
            }
            TypeScopeInputs.logFailure(error, path: request.snapshot.path)
            // These failures recur for the same request with a fixed parser and limits.
            switch error {
            case SourceSyntaxParserError.nodeLimitExceeded,
                 SourceSyntaxParserError.languageMismatch,
                 BundledGrammarSetupError.rejected:
                facts = nil
            default:
                return .completed(nil)
            }
        }
        let cost = key.estimatedCost + (facts?.estimatedCost ?? 0)
        if maximumEntries > 0, cost <= maximumCost {
            let limits = (entries: maximumEntries, cost: maximumCost)
            storage.withLock { $0.insert(key, facts: facts, cost: cost, limits: limits) }
        }
        return .completed(facts)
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

    private struct Storage {
        private var entries: [Key: Entry] = [:]
        private var cost = 0
        private var generation: UInt64 = 0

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
