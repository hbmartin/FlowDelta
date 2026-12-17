import FlowDeltaCore
import FlowDeltaParse
#if canImport(OSLog)
    import OSLog
#endif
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

    /// Each file's request, by the bytes of its path, so two files whose paths differ only in how an accent is
    /// composed each read their own text.
    let requests: [ExactPath: Request]

    init(files: [FileFlowDelta], swiftExtensionsOnly: Bool = false) {
        requests = files.reduce(into: [:]) { requests, file in
            guard let snapshot = file.comparison.new, TypeParameterScope.supports(snapshot.language) else { return }
            let targets = file.entityChanges.filter { $0.kind != .unchanged }.compactMap(\.new)
            let bodies = Self.requestedBodies(targets, in: file, swiftExtensionsOnly: swiftExtensionsOnly)
            if !bodies.isEmpty {
                let path = ExactPath(snapshot.path)
                let previous = requests[path]?.bodies ?? []
                requests[path] = Request(snapshot: snapshot, bodies: bodies.union(previous))
            }
        }
    }

    /// The scopes of the requested bodies, by path and then body ID. The scopes of two files whose paths differ only
    /// in how an accent is composed share their path's entry, where their body IDs, which hold the paths' bytes, keep
    /// them apart. The entry takes the spelling that sorts first by its bytes (`ExactPath`), whatever order a
    /// process's hashing gives the requests, so every process writes the same report.
    func resolve(using resolver: inout SwiftExtensionScopes, cancelledPaths: Set<ExactPath> = []) -> ConcernTypeScopes {
        requests.sorted { $0.key < $1.key }.reduce(into: [:]) { resolved, entry in
            let (path, request) = entry
            let scopes = resolver.files[path]?.bodies ?? [:]
            if scopes.count < request.bodies.count, !cancelledPaths.contains(path) {
                Self.logger.debug(
                    "Type scope unavailable for \(request.bodies.count - scopes.count) declarations in \(Self.logPath(path.path), privacy: .public)"
                )
            }
            for (id, scope) in scopes {
                resolved[path.path, default: [:]][id.rawValue] = resolver.parameters(for: scope, in: path.path).sorted()
            }
            if scopes.isEmpty, resolved[path.path] == nil {
                resolved[path.path] = [:]
            }
        }
    }

    static func logFailure(_ error: any Error, path: String) {
        let path = logPath(path)
        // os.Logger writes warnings at its error level, which the portable logger also provides.
        if error is SourceSyntaxParserError || error is BundledGrammarSetupError {
            logger
                .error(
                    "Could not parse \(path, privacy: .public) for type scopes: \(String(describing: error), privacy: .public)"
                )
        } else {
            logger
                .error(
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

    /// The last component of an absolute path, as `NSString.lastPathComponent` gives it; relative paths are kept.
    static func logPath(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        // Splitting scalars, not Characters, keeps a combining mark after a slash in the next component.
        return path.unicodeScalars.split(separator: "/").last.map { String(Substring($0)) } ?? "/"
    }
}

/// Bounded reuse of syntax-independent facts across legacy reports.
final class TypeScopeCache: Sendable {
    struct Resolution: Sendable {
        let scopes: ConcernTypeScopes
        let fallbackDiagnostics: [FallbackDiagnostic]
    }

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

    func resolve(
        _ inputs: TypeScopeInputs, retaining stored: ConcernTypeScopes? = nil
    ) throws(CancellationError) -> Resolution {
        try checkRegroupCancellation()
        var files: [ExactPath: TypeScopeFacts] = [:]
        var misses: [(Key, TypeScopeInputs.Request)] = []
        // Capture the hits before inserting misses can evict them.
        for (path, request) in inputs.requests {
            try checkRegroupCancellation()
            let key = Key(request)
            if let cached = storage.withLock({ $0.access(key) }) {
                files[path] = cached.facts
            } else {
                misses.append((key, request))
            }
        }
        var cancelledPaths: Set<ExactPath> = []
        for (key, request) in misses {
            try checkRegroupCancellation()
            switch try parseFacts(for: request, key: key) {
            case let .completed(facts):
                files[ExactPath(key.path)] = facts
            case .cancelled:
                cancelledPaths.insert(ExactPath(key.path))
            }
        }
        try checkRegroupCancellation()
        var resolver = SwiftExtensionScopes(files: files)
        let recovered = inputs.resolve(using: &resolver, cancelledPaths: cancelledPaths)
        try checkRegroupCancellation()
        guard let stored else { return Resolution(scopes: recovered, fallbackDiagnostics: []) }
        return try mergeRecovered(recovered, into: stored, for: inputs, cancelledPaths: cancelledPaths)
    }

    func mergeRecovered(
        _ recovered: ConcernTypeScopes,
        into stored: ConcernTypeScopes,
        for inputs: TypeScopeInputs,
        cancelledPaths: Set<ExactPath>,
        checkCancellation: () throws(CancellationError) -> Void = checkRegroupCancellation
    ) throws(CancellationError) -> Resolution {
        var result = stored
        var fallbackFiles: [(path: String, declarations: Int)] = []
        var retainedDeclarations = 0
        // A path's new entry takes the spelling that sorts first, as `TypeScopeInputs.resolve` gives it.
        for (file, request) in inputs.requests.sorted(by: { $0.key < $1.key }) where !cancelledPaths.contains(file) {
            try checkCancellation()
            let path = file.path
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
                fallbackFiles.append((path, retained))
            }
        }
        try checkCancellation()
        fallbackFiles.sort { ExactPath.precedes($0.path, $1.path) }
        var diagnostics = fallbackFiles.map { file in
            FallbackDiagnostic.file(path: file.path, declarations: file.declarations)
        }
        if !diagnostics.isEmpty {
            diagnostics.append(.summary(files: fallbackFiles.count, declarations: retainedDeclarations))
        }
        return Resolution(scopes: result, fallbackDiagnostics: diagnostics)
    }

    private enum ParseOutcome {
        case completed(TypeScopeFacts?)
        case cancelled
    }

    private func parseFacts(for request: TypeScopeInputs.Request, key: Key) throws(CancellationError) -> ParseOutcome {
        let facts: TypeScopeFacts?
        do {
            let tree = try parse(request.snapshot)
            try checkRegroupCancellation()
            let collected = request.collect(in: tree.root)
            try checkRegroupCancellation()
            facts = collected
        } catch {
            try checkRegroupCancellation()
            if error is CancellationError {
                return .cancelled
            }
            TypeScopeInputs.logFailure(error, path: request.snapshot.path)
            // These failures recur for the same request with a fixed parser and limits.
            switch error {
            case SourceSyntaxParserError.nodeLimitExceeded,
                 SourceSyntaxParserError.nestingLimitExceeded,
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

    /// Identifies a request by path, language, requested bodies and the SHA-256 of the UTF-8 text. The requested
    /// bodies' IDs hold the bytes of their path, which tell apart the requests of two files whose paths differ only in
    /// how an accent is composed.
    struct Key: Hashable {
        let path: String
        let language: SourceLanguage
        let digest: [UInt8]
        let bodies: Set<StableID>

        init(_ request: TypeScopeInputs.Request) {
            path = request.snapshot.path
            language = request.snapshot.language
            digest = SHA256.digest(request.snapshot.text.utf8)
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
