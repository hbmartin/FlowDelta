import FlowDeltaCore
import FlowDeltaMatch
import Foundation
#if canImport(OSLog)
    import OSLog
#endif

/// The stages of a revision analysis. The serial `analyze` and the concurrent `analyzeConcurrently` run these
/// stage functions on the same inputs in the same order of results, and differ only in how they schedule them:
///
/// 1. `parse` each side of each file and extract its entities, without flow graphs;
/// 2. `triage` the revision's entities and assign each change to its file;
/// 3. `flow` builds the function delta of each changed callable, building its flow graphs only then;
/// 4. `callGraph` reads every change and needs no delta;
/// 5. `assemble` collects the file deltas, and `report` resolves type scopes and groups concerns.
struct AnalysisPipeline: Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "RevisionAnalysis")
    let limits: AnalysisLimits
    let swiftExtensionScopes: SwiftExtensionScopeContext
    let groupConcerns: @Sendable (RevisionFlowDeltaReport) throws -> [FlowConcern]
    private let sourceAnalyzer = SourceAnalyzer()
    private let entityMatcher = EntityMatcher()
    private let syntaxMatcher = GumTreeMatcher()
    private let graphDeltaBuilder = MatchedFlowDeltaBuilder()
    private let callGraphBuilder = CallGraphBuilder()

    /// Parses one side of a file. A cancellation propagates; any other failure becomes the side's diagnostic.
    func parse(_ snapshot: SourceSnapshot?) throws -> ParsedSource {
        guard let snapshot else { return ParsedSource(analysis: nil, diagnostics: []) }
        do {
            let analysis = try sourceAnalyzer.parse(snapshot, limits: limits)
            return ParsedSource(analysis: analysis, diagnostics: analysis.diagnostics)
        } catch let error where !(error is CancellationError) {
            return ParsedSource(analysis: nil, diagnostics: [AnalysisDiagnostic(
                severity: .error,
                code: FlowDeltaAnalyzer.diagnosticCode(for: error),
                message: "Could not analyze \(snapshot.path): \(String(describing: error)).",
                path: snapshot.path
            )])
        }
    }

    /// Matches the revision's entities and lists the changed callables that need a function delta, in file order
    /// and then triage order.
    func triage(_ comparison: RevisionComparison, files: [ParsedFile]) -> TriagedRevision {
        var oldEntities: [SourceEntity] = []
        var newEntities: [SourceEntity] = []
        var oldLanguages: [String: SourceLanguage] = [:]
        var newLanguages: [String: SourceLanguage] = [:]
        var targetAnalyses: [String: SourceFileAnalysis] = [:]
        for file in files {
            if let analysis = file.old.analysis, let snapshot = file.comparison.old {
                oldLanguages[snapshot.path] = analysis.tree.snapshot.language
                oldEntities.append(contentsOf: analysis.entities)
            }
            if let analysis = file.new.analysis, let snapshot = file.comparison.new {
                newLanguages[snapshot.path] = analysis.tree.snapshot.language
                targetAnalyses[snapshot.path] = analysis
                newEntities.append(contentsOf: analysis.entities)
            }
        }
        let changes = entityMatcher.triage(old: oldEntities, new: newEntities).changes
        let fileChanges = Self.group(changes, by: files.map(\.comparison))
        var requests: [FlowRequest] = []
        for (index, changes) in fileChanges.enumerated() {
            for change in changes where change.kind != .unchanged
                && SourceAnalyzer.supportsFlow(change.old?.kind ?? change.new?.kind)
            {
                requests.append(FlowRequest(
                    fileIndex: index,
                    change: change,
                    oldLanguage: change.old.flatMap { oldLanguages[$0.path] },
                    newLanguage: change.new.flatMap { newLanguages[$0.path] }
                ))
            }
        }
        return TriagedRevision(
            comparison: comparison,
            files: files,
            changes: changes,
            fileChanges: fileChanges,
            flowRequests: requests,
            targetAnalyses: targetAnalyses
        )
    }

    /// Builds a changed callable's flow graphs, matches its syntax and builds its function delta. An entity over
    /// the syntax node limit, or one without any flow graph, gets a diagnostic instead.
    func flow(for request: FlowRequest, in revision: TriagedRevision) throws -> ChangeFlow {
        try Task.checkCancellation()
        let change = request.change
        let path = revision.files[request.fileIndex].comparison.path
        if let diagnostic = syntaxLimitDiagnostic(for: change, path: path) {
            return ChangeFlow(delta: nil, old: nil, new: nil, diagnostic: diagnostic)
        }
        let old = try entityFlow(change.old, language: request.oldLanguage)
        let new = try entityFlow(change.new, language: request.newLanguage)
        guard old?.graph != nil || new?.graph != nil else {
            return ChangeFlow(delta: nil, old: old, new: new, diagnostic: AnalysisDiagnostic(
                severity: .warning,
                code: .unsupportedConstruct,
                message: "No flow graph was available for \(change.new?.qualifiedName ?? change.old?.qualifiedName ?? "entity").",
                path: path,
                range: change.new?.range ?? change.old?.range
            ))
        }
        let editScript: EditScript? = if let oldEntity = change.old, let newEntity = change.new {
            syntaxMatcher.match(old: oldEntity.body, new: newEntity.body)
        } else {
            nil
        }
        let delta = graphDeltaBuilder.build(
            entityChange: change,
            editScript: editScript,
            oldGraph: old?.graph,
            newGraph: new?.graph,
            oldDataGraph: old?.dataGraph,
            newDataGraph: new?.dataGraph
        )
        return ChangeFlow(delta: delta, old: old, new: new, diagnostic: nil)
    }

    /// The call graph of every entity change; it reads no function delta.
    func callGraph(for revision: TriagedRevision) -> CallGraph {
        callGraphBuilder.build(from: revision.changes)
    }

    /// Collects each file's changes, function deltas and diagnostics. `flows` are the results of
    /// `revision.flowRequests`, in that order.
    ///
    /// A file's diagnostics list each side's parse diagnostics followed by its skipped flow graphs in source order,
    /// base side first, and then the diagnostics of its changes in triage order.
    func assemble(_ revision: TriagedRevision, flows: [ChangeFlow]) -> AssembledRevision {
        var oldFlowDiagnostics: [StableID: AnalysisDiagnostic] = [:]
        var newFlowDiagnostics: [StableID: AnalysisDiagnostic] = [:]
        var functionDeltas = [[FunctionFlowDelta]](repeating: [], count: revision.files.count)
        var changeDiagnostics = [[AnalysisDiagnostic]](repeating: [], count: revision.files.count)
        for (request, flow) in zip(revision.flowRequests, flows) {
            if let id = request.change.old?.id, let diagnostic = flow.old?.diagnostic {
                oldFlowDiagnostics[id] = diagnostic
            }
            if let id = request.change.new?.id, let diagnostic = flow.new?.diagnostic {
                newFlowDiagnostics[id] = diagnostic
            }
            if let delta = flow.delta {
                functionDeltas[request.fileIndex].append(delta)
            }
            if let diagnostic = flow.diagnostic {
                changeDiagnostics[request.fileIndex].append(diagnostic)
            }
        }
        var files: [FileFlowDelta] = []
        var errors: [AnalysisDiagnostic] = []
        for (index, file) in revision.files.enumerated() {
            let diagnostics = file.old.diagnostics(adding: oldFlowDiagnostics)
                + file.new.diagnostics(adding: newFlowDiagnostics)
                + changeDiagnostics[index]
            files.append(FileFlowDelta(
                comparison: file.comparison,
                entityChanges: revision.fileChanges[index],
                functionDeltas: functionDeltas[index],
                diagnostics: diagnostics
            ))
            errors.append(contentsOf: diagnostics.filter { $0.severity == .error })
        }
        return AssembledRevision(files: files, diagnostics: errors)
    }

    /// Resolves concern type scopes, builds the report and groups its concerns. Throws `CancellationError` when
    /// the task is cancelled by the time grouping ends, rather than return a report.
    func report(
        _ revision: TriagedRevision,
        assembled: AssembledRevision,
        callGraph: CallGraph
    ) throws -> RevisionFlowDeltaReport {
        let scopes = try swiftExtensionScopes.resolve(
            for: assembled.files,
            target: revision.comparison.target,
            analyses: revision.targetAnalyses,
            limits: limits
        )
        let report = RevisionFlowDeltaReport(
            base: revision.comparison.base,
            target: revision.comparison.target,
            files: assembled.files,
            callGraph: callGraph,
            diagnostics: assembled.diagnostics,
            concerns: nil,
            concernTypeScopes: scopes,
            concernScopeVersion: RevisionFlowDeltaReport.currentConcernScopeVersion
        )
        let grouped = try report.with(concerns: groupConcerns(report))
        try Task.checkCancellation()
        Self.logger.notice(
            "Analyzed revision delta: \(grouped.files.count) files, \(grouped.entityChanges.count) entities, \(grouped.functionDeltas.count) functions, \(grouped.concerns?.count ?? 0) concerns"
        )
        return grouped
    }

    private func entityFlow(_ entity: SourceEntity?, language: SourceLanguage?) throws -> EntityFlow? {
        guard let entity, let language, SourceAnalyzer.buildsFlow(for: entity) else { return nil }
        return try sourceAnalyzer.flow(for: entity, language: language, limits: limits)
    }

    /// A `.resourceLimit` warning when either side of `change` has more syntax nodes than an entity may.
    private func syntaxLimitDiagnostic(for change: EntityChange, path: String) -> AnalysisDiagnostic? {
        let limit = limits.maximumSyntaxNodesPerEntity
        let largest = [change.old, change.new].compactMap { $0.map { Self.syntaxNodeCount(of: $0.body) } }.max()
        guard let largest, largest > limit else { return nil }
        return AnalysisDiagnostic(
            severity: .warning,
            code: .resourceLimit,
            message: "Skipped flow delta for \(change.new?.qualifiedName ?? change.old?.qualifiedName ?? "entity"): \(largest) syntax nodes exceed the limit of \(limit).",
            path: path,
            range: change.new?.range ?? change.old?.range
        )
    }

    /// The number of nodes in the subtree at `root`, counting `root`.
    static func syntaxNodeCount(of root: SyntaxNode) -> Int {
        var count = 0
        var pending = [root]
        while let node = pending.popLast() {
            count += 1
            pending.append(contentsOf: node.children)
        }
        return count
    }

    /// Assigns each change to the first file it ends up in, or for a removal the first file it was removed from.
    /// Files that compare the same paths share their changes.
    static func group(_ changes: [EntityChange], by files: [FileComparison]) -> [[EntityChange]] {
        var firstByNewPath: [String: Int] = [:]
        var firstByOldPath: [String: Int] = [:]
        for (index, file) in files.enumerated().reversed() {
            if let path = file.new?.path {
                firstByNewPath[path] = index
            }
            if let path = file.old?.path {
                firstByOldPath[path] = index
            }
        }
        let keys = files.map { FilePaths(old: $0.old?.path, new: $0.new?.path) }
        var changesByFile: [FilePaths: [EntityChange]] = [:]
        for change in changes {
            guard let destination = change.new?.path ?? change.old?.path else { continue }
            let removedFrom = change.new == nil ? firstByOldPath[destination] : nil
            let candidates = [firstByNewPath[destination], removedFrom].compactMap(\.self)
            if let index = candidates.min() {
                changesByFile[keys[index], default: []].append(change)
            }
        }
        return keys.map { changesByFile[$0] ?? [] }
    }

    private struct FilePaths: Hashable {
        let old: String?
        let new: String?
    }
}

/// One side of a compared file after parsing: its entities without flow graphs, or the diagnostic that explains
/// why it has none.
struct ParsedSource: Sendable {
    let analysis: SourceFileAnalysis?
    let diagnostics: [AnalysisDiagnostic]

    /// The side's diagnostics followed by the flow diagnostics of its entities, in source order.
    func diagnostics(adding flowDiagnostics: [StableID: AnalysisDiagnostic]) -> [AnalysisDiagnostic] {
        guard !flowDiagnostics.isEmpty, let analysis else { return diagnostics }
        return diagnostics + analysis.entities.compactMap { flowDiagnostics[$0.id] }
    }
}

struct ParsedFile: Sendable {
    let comparison: FileComparison
    let old: ParsedSource
    let new: ParsedSource
}

/// A changed callable that needs a function delta, with the languages of its sides and the file it belongs to.
struct FlowRequest: Sendable {
    let fileIndex: Int
    let change: EntityChange
    let oldLanguage: SourceLanguage?
    let newLanguage: SourceLanguage?
}

/// A revision after triage: every change, each file's changes, and the changes that need a function delta.
struct TriagedRevision: Sendable {
    let comparison: RevisionComparison
    let files: [ParsedFile]
    let changes: [EntityChange]
    /// The changes of each file in `files`, by index.
    let fileChanges: [[EntityChange]]
    let flowRequests: [FlowRequest]
    /// The target side of each file by path, for resolving concern type scopes.
    let targetAnalyses: [String: SourceFileAnalysis]
}

/// The outcome of one flow request: a function delta, or the diagnostic that explains its absence, and the flow
/// graphs of each side.
struct ChangeFlow: Sendable {
    let delta: FunctionFlowDelta?
    let old: EntityFlow?
    let new: EntityFlow?
    let diagnostic: AnalysisDiagnostic?
}

struct AssembledRevision: Sendable {
    let files: [FileFlowDelta]
    /// The error diagnostics of every file, in file order.
    let diagnostics: [AnalysisDiagnostic]
}
