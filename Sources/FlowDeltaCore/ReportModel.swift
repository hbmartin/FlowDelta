import Foundation

/// Target paths and body IDs mapped to their known enclosing type parameter names.
package typealias ConcernTypeScopes = [String: [String: [String]]]

public struct FileFlowDelta: Codable, Hashable, Sendable, Identifiable {
    public let id: StableID
    public let comparison: FileComparison
    public let entityChanges: [EntityChange]
    public let functionDeltas: [FunctionFlowDelta]
    public let diagnostics: [AnalysisDiagnostic]

    public init(
        comparison: FileComparison,
        entityChanges: [EntityChange],
        functionDeltas: [FunctionFlowDelta],
        diagnostics: [AnalysisDiagnostic] = []
    ) {
        id = StableID(
            namespace: "file-delta",
            components: [comparison.old?.path ?? "", comparison.new?.path ?? ""]
        )
        self.comparison = comparison
        self.entityChanges = entityChanges
        self.functionDeltas = functionDeltas.sorted { $0.displayName < $1.displayName }
        self.diagnostics = diagnostics
    }

    public var path: String {
        comparison.path
    }
}

public struct RevisionFlowDeltaReport: Codable, Hashable, Sendable {
    /// The resolver version that new analyses write to `concernScopeVersion`.
    public static let currentConcernScopeVersion = 2

    public let base: RevisionIdentity
    public let target: RevisionIdentity
    public let files: [FileFlowDelta]
    public let callGraph: CallGraph?
    public let diagnostics: [AnalysisDiagnostic]
    /// The revision's changes grouped by concern, behavioral groups first. Absent in 0.2 reports.
    public let concerns: [FlowConcern]?
    /// An empty list is a known scope without parameters. A missing body has no verified scope.
    package let concernTypeScopes: ConcernTypeScopes?
    /// The resolver version recorded when the report's concern scopes were computed.
    /// `nil` for unversioned reports and reports created with the public initializer.
    public let concernScopeVersion: Int?

    public init(
        base: RevisionIdentity,
        target: RevisionIdentity,
        files: [FileFlowDelta],
        callGraph: CallGraph? = nil,
        diagnostics: [AnalysisDiagnostic] = [],
        concerns: [FlowConcern]? = nil
    ) {
        self.init(
            base: base,
            target: target,
            files: files,
            callGraph: callGraph,
            diagnostics: diagnostics,
            concerns: concerns,
            concernTypeScopes: nil,
            concernScopeVersion: nil
        )
    }

    package init(
        base: RevisionIdentity,
        target: RevisionIdentity,
        files: [FileFlowDelta],
        callGraph: CallGraph?,
        diagnostics: [AnalysisDiagnostic],
        concerns: [FlowConcern]?,
        concernTypeScopes: ConcernTypeScopes?,
        concernScopeVersion: Int?
    ) {
        self.base = base
        self.target = target
        self.files = files.sorted { $0.path < $1.path }
        self.callGraph = callGraph
        self.diagnostics = diagnostics
        self.concerns = concerns
        self.concernTypeScopes = concernTypeScopes
        self.concernScopeVersion = concernScopeVersion
    }

    /// The same report with `concerns`.
    public func with(concerns: [FlowConcern]?) -> RevisionFlowDeltaReport {
        RevisionFlowDeltaReport(
            base: base,
            target: target,
            files: files,
            callGraph: callGraph,
            diagnostics: diagnostics,
            concerns: concerns,
            concernTypeScopes: concernTypeScopes,
            concernScopeVersion: concernScopeVersion
        )
    }

    public var entityChanges: [EntityChange] {
        files.flatMap(\.entityChanges)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.base == rhs.base && lhs.target == rhs.target && lhs.files == rhs.files
            && lhs.callGraph == rhs.callGraph && lhs.diagnostics == rhs.diagnostics && lhs.concerns == rhs.concerns
            && lhs.concernScopeVersion == rhs.concernScopeVersion
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(base)
        hasher.combine(target)
        hasher.combine(files)
        hasher.combine(callGraph)
        hasher.combine(diagnostics)
        hasher.combine(concerns)
        hasher.combine(concernScopeVersion)
    }

    public var functionDeltas: [FunctionFlowDelta] {
        files.flatMap(\.functionDeltas)
    }

    public func count(of kind: EntityChangeKind) -> Int {
        entityChanges.count { $0.kind == kind }
    }

    public func enrichingCallGraph(
        using enricher: any CallGraphEnriching,
        sourceFiles: [String]
    ) throws -> RevisionFlowDeltaReport {
        guard let callGraph else { return self }
        return try RevisionFlowDeltaReport(
            base: base,
            target: target,
            files: files,
            callGraph: enricher.enrich(callGraph, sourceFiles: sourceFiles),
            diagnostics: diagnostics,
            concerns: concerns,
            concernTypeScopes: concernTypeScopes,
            concernScopeVersion: concernScopeVersion
        )
    }
}

public extension FunctionFlowDelta {
    var displayName: String {
        entityChange.new?.qualifiedName ?? entityChange.old?.qualifiedName ?? "<unknown>"
    }

    var path: String {
        entityChange.new?.path ?? entityChange.old?.path ?? ""
    }

    func count(of state: DeltaState) -> Int {
        nodes.count { $0.state == state }
    }
}
