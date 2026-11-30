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
        var roots = analyses.mapValues(\.tree.root)
        var verifiedPaths: Set<String> = []
        if targetRevision == target, !bindings.isEmpty {
            verifiedPaths = Set(analyses.values.compactMap { analysis in
                let snapshot = analysis.tree.snapshot
                return snapshot.language == .swift && snapshot.revision == target ? snapshot.path : nil
            })
            let comparisonPaths = Set(files.compactMap { $0.comparison.new?.path })
            for snapshot in supplementalTargets(excluding: comparisonPaths, limits: limits) {
                try Task.checkCancellation()
                do {
                    roots[snapshot.path] = try SourceSyntaxParser().parse(snapshot, limits: limits).root
                    verifiedPaths.insert(snapshot.path)
                } catch {
                    TypeScopeInputs.logFailure(error, path: snapshot.path)
                }
            }
        }
        try Task.checkCancellation()
        return TypeScopeInputs(files: files).resolve(in: roots, bindings: bindings, verifiedPaths: verifiedPaths)
    }

    private func supplementalTargets(
        excluding comparisonPaths: Set<String>,
        limits: AnalysisLimits
    ) -> [SourceSnapshot] {
        let needed = Set(bindings.flatMap { [$0.extensionLocation.path, $0.nominalDeclaration.path] })
        let byPath = Dictionary(grouping: supplementalSources, by: \.path)
        let targets = needed.subtracting(comparisonPaths).sorted().compactMap { path -> SourceSnapshot? in
            guard let sources = byPath[path], sources.count == 1, let snapshot = sources.first,
                  snapshot.revision == targetRevision, snapshot.language == .swift,
                  snapshot.text.utf8.count <= limits.maximumBlobBytes
            else { return nil }
            return snapshot
        }
        return Array(targets.prefix(max(0, limits.maximumChangedFiles)))
    }
}
