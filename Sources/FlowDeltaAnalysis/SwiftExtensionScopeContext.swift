import FlowDeltaCore
import FlowDeltaParse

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
    func resolve(
        for files: [FileFlowDelta],
        target: RevisionIdentity,
        analyses: [String: SourceFileAnalysis],
        limits: AnalysisLimits
    ) throws -> ConcernTypeScopes {
        try Task.checkCancellation()
        let inputs = TypeScopeInputs(files: files)
        let facts = inputs.requests.compactMapValues { request in
            analyses[request.snapshot.path].map { request.collect(in: $0.tree.root) }
        }
        let activeBindings = targetRevision == target ? bindings : []
        let verifiedPaths: Set<String> = activeBindings.isEmpty ? [] : Set(analyses.values.compactMap { analysis in
            let snapshot = analysis.tree.snapshot
            return snapshot.language == .swift && snapshot.revision == target ? snapshot.path : nil
        })
        var resolver = SwiftExtensionScopes(files: facts, bindings: activeBindings, verifiedPaths: verifiedPaths)
        if !activeBindings.isEmpty {
            let comparisonPaths = Set(files.compactMap { $0.comparison.new?.path })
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
                } else if !comparisonPaths.contains(path),
                          let facts = supplementalFacts(from: sources[path], limits: limits, remaining: &remaining)
                {
                    resolver.addVerifiedFile(facts, at: path)
                }
            }
            if let ancestor = resolver.enclosingExtension(for: nominal) {
                pending.append(ancestor)
            }
        }
    }

    private func supplementalFacts(
        from sources: [SourceSnapshot]?, limits: AnalysisLimits, remaining: inout Int
    ) -> TypeScopeFacts? {
        guard remaining > 0, let sources, sources.count == 1, let snapshot = sources.first,
              snapshot.revision == targetRevision, snapshot.language == .swift,
              snapshot.text.utf8.count <= limits.maximumBlobBytes
        else { return nil }
        remaining -= 1
        do {
            let tree = try SourceSyntaxParser().parse(snapshot, limits: limits)
            return TypeScopeFacts(in: tree.root, language: .swift, requestedBodies: [])
        } catch {
            TypeScopeInputs.logFailure(error, path: snapshot.path)
            return nil
        }
    }
}
