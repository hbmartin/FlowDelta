import FlowDeltaCore
import FlowDeltaParse
#if canImport(OSLog)
    import OSLog
#endif

/// A compiler-resolved relationship between an extension and its nominal declaration.
public struct SwiftExtensionBinding: Hashable, Sendable {
    public struct Location: Hashable, Sendable {
        public let path: String
        /// Zero-based UTF-8 offset of the declaration name, starting at its first component.
        public let utf8Offset: Int

        public init(path: String, utf8Offset: Int) {
            self.path = path
            self.utf8Offset = utf8Offset
        }
    }

    public let extensionLocation: Location
    public let nominalDeclaration: Location

    public init(extensionLocation: Location, nominalDeclaration: Location) {
        self.extensionLocation = extensionLocation
        self.nominalDeclaration = nominalDeclaration
    }
}

/// Verified Swift bindings for the target revision. Supplemental sources only supply declaration scopes.
public struct SwiftExtensionScopeContext: Sendable {
    /// Must equal the comparison's target identity, including its exact revision spelling.
    public let targetRevision: RevisionIdentity
    public let bindings: [SwiftExtensionBinding]
    public let supplementalSources: [SourceSnapshot]

    public init(
        targetRevision: RevisionIdentity,
        bindings: [SwiftExtensionBinding],
        supplementalSources: [SourceSnapshot] = []
    ) {
        self.targetRevision = targetRevision
        self.bindings = bindings
        self.supplementalSources = supplementalSources
    }
}

extension SwiftExtensionScopeContext {
    enum SupplementalSkipReason: String, Error {
        case missingSnapshot = "no supplemental snapshot supplied"
        case duplicateSnapshots = "multiple supplemental snapshots supplied"
        case snapshotMismatch = "snapshot revision or language does not match the Swift target"
        case oversizedSnapshot = "snapshot exceeds the blob size limit"
        case exhaustedBudget = "supplemental parse budget exhausted"
        case unverifiedComparisonSnapshot = "comparison snapshot could not be verified"
    }

    func resolve(
        for files: [FileFlowDelta],
        target: RevisionIdentity,
        analyses: [String: SourceFileAnalysis],
        unavailablePaths: Set<String> = [],
        limits: AnalysisLimits
    ) throws -> ConcernTypeScopes {
        try Task.checkCancellation()
        let inputs = TypeScopeInputs(files: files)
        let facts = inputs.requests.compactMapValues { request in
            analyses[request.snapshot.path].map { request.collect(in: $0.tree.root) }
        }
        let matchesTarget = targetRevision == target
        if !matchesTarget, !bindings.isEmpty {
            TypeScopeInputs.logger.notice(
                "Ignored \(bindings.count) Swift extension bindings because the context revision differs from the comparison target"
            )
        }
        let activeBindings = matchesTarget ? bindings : []
        let verifiedPaths: Set<String> = activeBindings.isEmpty ? [] : Set(analyses.values.compactMap { analysis in
            let snapshot = analysis.tree.snapshot
            return snapshot.language == .swift && snapshot.revision == target ? snapshot.path : nil
        })
        var resolver = SwiftExtensionScopes(files: facts, bindings: activeBindings, verifiedPaths: verifiedPaths)
        if !activeBindings.isEmpty {
            let comparisonPaths = Set(files.compactMap { $0.comparison.new?.path }).union(unavailablePaths)
            try loadReachableNominals(
                using: &resolver,
                analyses: analyses,
                comparisonPaths: comparisonPaths,
                limits: limits
            )
        }
        try Task.checkCancellation()
        return inputs.resolve(using: &resolver)
    }

    private func loadReachableNominals(
        using resolver: inout SwiftExtensionScopes,
        analyses: [String: SourceFileAnalysis],
        comparisonPaths: Set<String>,
        limits: AnalysisLimits
    ) throws {
        var pending = resolver.changedBodyExtensions
        guard !pending.isEmpty else { return }
        let sources = Dictionary(grouping: supplementalSources, by: \.path)
        var visited: Set<SwiftExtensionBinding.Location> = []
        var attemptedPaths = Set(resolver.files.keys)
        var remaining = max(0, limits.maximumChangedFiles)
        var index = 0
        while index < pending.count {
            try Task.checkCancellation()
            let occurrence = pending[index]
            index += 1
            guard visited.insert(occurrence).inserted, let nominal = resolver.nominalMatch(for: occurrence) else {
                continue
            }
            let path = nominal.location.path
            if attemptedPaths.insert(path).inserted {
                if resolver.verifiedPaths.contains(path), let analysis = analyses[path] {
                    let facts = TypeScopeFacts(in: analysis.tree.root, language: .swift, requestedBodies: [])
                    resolver.addVerifiedFile(facts, at: path)
                } else if comparisonPaths.contains(path) {
                    Self.logSkippedDependency(path, reason: .unverifiedComparisonSnapshot)
                } else if let facts = try supplementalFacts(
                    at: path, from: sources[path], limits: limits, remaining: &remaining
                ) {
                    resolver.addVerifiedFile(facts, at: path)
                }
            }
            if let ancestor = resolver.enclosingExtension(for: nominal) {
                pending.append(ancestor)
            }
        }
    }

    private func supplementalFacts(
        at path: String, from sources: [SourceSnapshot]?, limits: AnalysisLimits, remaining: inout Int
    ) throws -> TypeScopeFacts? {
        let snapshot: SourceSnapshot
        switch supplementalSnapshot(from: sources, limits: limits, remaining: remaining) {
        case let .success(eligible):
            snapshot = eligible
        case let .failure(reason):
            Self.logSkippedDependency(path, reason: reason)
            return nil
        }
        remaining -= 1
        do {
            let tree = try SourceSyntaxParser().parse(snapshot, limits: limits)
            try Task.checkCancellation()
            return TypeScopeFacts(in: tree.root, language: .swift, requestedBodies: [])
        } catch let error where !(error is CancellationError) {
            TypeScopeInputs.logFailure(error, path: snapshot.path)
            return nil
        }
    }

    func supplementalSnapshot(
        from sources: [SourceSnapshot]?, limits: AnalysisLimits, remaining: Int
    ) -> Result<SourceSnapshot, SupplementalSkipReason> {
        guard let sources, let snapshot = sources.first else {
            return .failure(.missingSnapshot)
        }
        guard sources.count == 1 else {
            return .failure(.duplicateSnapshots)
        }
        guard snapshot.revision == targetRevision, snapshot.language == .swift else {
            return .failure(.snapshotMismatch)
        }
        guard snapshot.text.utf8.count <= limits.maximumBlobBytes else {
            return .failure(.oversizedSnapshot)
        }
        guard remaining > 0 else {
            return .failure(.exhaustedBudget)
        }
        return .success(snapshot)
    }

    private static func logSkippedDependency(_ path: String, reason: SupplementalSkipReason) {
        TypeScopeInputs.logger.debug(
            "Skipped Swift scope dependency \(TypeScopeInputs.logPath(path), privacy: .public): \(reason.rawValue, privacy: .public)"
        )
    }
}
