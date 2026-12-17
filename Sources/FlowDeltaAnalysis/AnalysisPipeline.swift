import FlowDeltaCore
import FlowDeltaMatch
import Foundation
#if canImport(OSLog)
    import OSLog
#endif

/// The stages of a revision analysis. The serial `analyze` and the concurrent `analyzeConcurrently` run these
/// stage functions on the same inputs in the same order of results, and differ only in how they schedule them:
///
/// 1. `parse` each side of each `distinctFiles` entry and extract its entities, without flow graphs;
/// 2. `triage` the revision's entities and assign each change to its file;
/// 3. `flow` builds the function delta of each changed callable, building its flow graphs only then;
/// 4. `callGraph` reads every change and needs no delta;
/// 5. `assemble` collects the file deltas, and `report` resolves type scopes and groups concerns.
struct AnalysisPipeline: Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "RevisionAnalysis")
    let limits: AnalysisLimits
    let swiftExtensionScopes: SwiftExtensionScopeContext
    let stages: AnalysisStages
    private let sourceAnalyzer = SourceAnalyzer()
    private let entityMatcher = EntityMatcher()
    private let syntaxMatcher = GumTreeMatcher()
    private let graphDeltaBuilder = MatchedFlowDeltaBuilder()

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
    /// and then triage order. A file that failed on either side takes no part in matching, and its other side's
    /// analysis resolves no concern type scope. Throws `CancellationError` when the task is cancelled by the time
    /// matching ends.
    func triage(_ comparison: RevisionComparison, files: [ParsedFile]) throws -> TriagedRevision {
        var oldEntities: [SourceEntity] = []
        var newEntities: [SourceEntity] = []
        var oldLanguages: [ExactPath: SourceLanguage] = [:]
        var newLanguages: [ExactPath: SourceLanguage] = [:]
        var oldRust: [ExactPath: RustModules.FileFacts] = [:]
        var newRust: [ExactPath: RustModules.FileFacts] = [:]
        var targetAnalyses: [ExactPath: SourceFileAnalysis] = [:]
        for file in files {
            let matches = !file.failedOnEitherSide
            if let analysis = file.old.analysis, let snapshot = file.comparison.old {
                oldLanguages[ExactPath(snapshot.path)] = analysis.tree.snapshot.language
                if matches {
                    if let facts = snapshot.rustFacts {
                        oldRust[ExactPath(snapshot.path)] = facts
                    }
                    oldEntities.append(contentsOf: analysis.entities)
                }
            }
            if let analysis = file.new.analysis, let snapshot = file.comparison.new {
                newLanguages[ExactPath(snapshot.path)] = analysis.tree.snapshot.language
                if matches {
                    if let facts = snapshot.rustFacts {
                        newRust[ExactPath(snapshot.path)] = facts
                    }
                    targetAnalyses[ExactPath(snapshot.path)] = analysis
                    newEntities.append(contentsOf: analysis.entities)
                }
            }
        }
        let changes = entityMatcher.triage(old: oldEntities, new: newEntities).changes
        try Task.checkCancellation()
        let fileChanges = Self.group(changes, by: files.map(\.comparison))
        var requests: [FlowRequest] = []
        for (index, changes) in fileChanges.enumerated() {
            for change in changes where change.kind != .unchanged
                && SourceAnalyzer.supportsFlow(change.old?.kind ?? change.new?.kind)
            {
                requests.append(FlowRequest(
                    fileIndex: index,
                    change: change,
                    oldLanguage: change.old.flatMap { oldLanguages[ExactPath($0.path)] },
                    newLanguage: change.new.flatMap { newLanguages[ExactPath($0.path)] },
                    oldRustFacts: change.old.flatMap { oldRust[ExactPath($0.path)] },
                    newRustFacts: change.new.flatMap { newRust[ExactPath($0.path)] }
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

    /// Builds a changed callable's flow graphs, matches its syntax and builds its function delta.
    ///
    /// A change gets a diagnostic instead of a delta when a side with a body has more body syntax nodes than an
    /// entity may, when building a side's flow fails, or when neither side has a flow graph. A cancellation
    /// propagates.
    func flow(for request: FlowRequest, in revision: TriagedRevision) throws -> ChangeFlow {
        try Task.checkCancellation()
        let change = request.change
        let path = revision.files[request.fileIndex].comparison.path
        let oldSide = Self.flowSide(change.old, language: request.oldLanguage)
        let newSide = Self.flowSide(change.new, language: request.newLanguage)
        if let diagnostic = syntaxLimitDiagnostic(for: change, sides: [oldSide, newSide], path: path) {
            return ChangeFlow(delta: nil, old: nil, new: nil, diagnostic: diagnostic)
        }
        let old: EntityFlow?
        let new: EntityFlow?
        do {
            old = try oldSide.map { try buildFlow($0.entity, language: $0.language, rustFacts: request.oldRustFacts) }
            new = try newSide.map { try buildFlow($0.entity, language: $0.language, rustFacts: request.newRustFacts) }
        } catch let error where !(error is CancellationError) {
            return ChangeFlow(delta: nil, old: nil, new: nil, diagnostic: AnalysisDiagnostic(
                severity: .error,
                code: FlowDeltaAnalyzer.diagnosticCode(for: error),
                message: "Could not build the flow of \(Self.name(of: change)): \(String(describing: error)).",
                path: path,
                range: change.new?.range ?? change.old?.range
            ))
        }
        guard old?.graph != nil || new?.graph != nil else {
            return ChangeFlow(delta: nil, old: old, new: new, diagnostic: AnalysisDiagnostic(
                severity: .warning,
                code: .unsupportedConstruct,
                message: "No flow graph was available for \(Self.name(of: change)).",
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

    private func buildFlow(
        _ entity: SourceEntity, language: SourceLanguage, rustFacts: RustModules.FileFacts?
    ) throws -> EntityFlow {
        if language == .rust {
            return try SourceAnalyzer().flow(for: entity, language: language, limits: limits, rustFacts: rustFacts)
        }
        return try stages.buildFlow(entity, language, limits)
    }

    /// The call graph of every entity change, which reads each file's snapshots and changes but no function delta.
    /// A file that failed on either side is left out, so its snapshots' imports and aliases resolve no call.
    ///
    /// The builder stops early when the task is cancelled; this then throws `CancellationError` rather than return
    /// a partial graph.
    func callGraph(for revision: TriagedRevision) throws -> CallGraph {
        let files = zip(revision.files, revision.fileChanges).compactMap { file, changes in
            file.failedOnEitherSide
                ? nil
                : FileFlowDelta(comparison: file.comparison, entityChanges: changes, functionDeltas: [])
        }
        var pythonImports = RevisionPythonImports()
        for file in revision.files where !file.failedOnEitherSide {
            try Task.checkCancellation()
            if let tree = file.old.analysis?.tree, tree.snapshot.language == .python {
                pythonImports.base[ExactPath(tree.snapshot.path)] = PythonModuleImports(root: tree.root)
            }
            if let tree = file.new.analysis?.tree, tree.snapshot.language == .python {
                pythonImports.target[ExactPath(tree.snapshot.path)] = PythonModuleImports(root: tree.root)
            }
        }
        let graph = stages.buildCallGraph(files, pythonImports)
        try Task.checkCancellation()
        return graph
    }

    /// Collects each file's changes, function deltas and diagnostics. `flows` are the results of
    /// `revision.flowRequests`, in that order.
    ///
    /// A file's diagnostics list each side's parse diagnostics followed by its skipped flow graphs in source order,
    /// base side first, then the diagnostics of its changes in triage order, and last a warning about repeats.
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
                + (file.repeatDiagnostic.map { [$0] } ?? [])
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

    /// Resolves concern type scopes, builds the report and groups its concerns. A file that failed on either side is
    /// left out of grouping, so its snapshots' imports and aliases link no member. Throws `CancellationError` when
    /// the task is cancelled by the time grouping ends, rather than return a report.
    func report(
        _ revision: TriagedRevision,
        assembled: AssembledRevision,
        callGraph: CallGraph
    ) throws -> RevisionFlowDeltaReport {
        let failures = FailedAnalysisFiles(files: assembled.files, diagnostics: assembled.diagnostics)
        let scopes = try swiftExtensionScopes.resolve(
            for: failures.analyzed(in: assembled.files),
            target: revision.comparison.target,
            analyses: revision.targetAnalyses.filter { !failures.contains(path: $0.key.path) },
            unavailablePaths: Set(assembled.files.filter(failures.contains).compactMap { $0.comparison.new?.path }),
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
        let grouped = try report.with(concerns: stages.groupConcerns(failures.forRegrouping(report)))
        try Task.checkCancellation()
        Self.logger.notice(
            "Analyzed revision delta: \(grouped.files.count) files, \(grouped.entityChanges.count) entities, \(grouped.functionDeltas.count) functions, \(grouped.concerns?.count ?? 0) concerns"
        )
        return grouped
    }

    /// The side of a change that gets flow graphs: a callable with a body, in a file whose language is known.
    private static func flowSide(
        _ entity: SourceEntity?,
        language: SourceLanguage?
    ) -> (entity: SourceEntity, language: SourceLanguage)? {
        guard let entity, let language, SourceAnalyzer.buildsFlow(for: entity) else { return nil }
        return (entity, language)
    }

    /// A `.resourceLimit` warning when a side with a body has more body syntax nodes than an entity may. A bodiless
    /// side, such as a TypeScript interface method, has no flow to skip.
    private func syntaxLimitDiagnostic(
        for change: EntityChange,
        sides: [(entity: SourceEntity, language: SourceLanguage)?],
        path: String
    ) -> AnalysisDiagnostic? {
        let limit = limits.maximumSyntaxNodesPerEntity
        let largest = sides.compactMap { $0.map { SourceAnalyzer.syntaxNodeCount(of: $0.entity.body) } }.max()
        guard let largest, largest > limit else { return nil }
        return AnalysisDiagnostic(
            severity: .warning,
            code: .resourceLimit,
            message: "Skipped flow delta for \(Self.name(of: change)): \(largest) body syntax nodes exceed the limit of \(limit).",
            path: path,
            range: change.new?.range ?? change.old?.range
        )
    }

    private static func name(of change: EntityChange) -> String {
        change.new?.qualifiedName ?? change.old?.qualifiedName ?? "entity"
    }

    /// The comparison's files with each pair of old and new paths once, in order. A repeated pair would be parsed
    /// and triaged twice, which doubles its entities, changes and deltas, so only the pair's first comparison is
    /// analyzed and it counts the repeats it stands for. Paths repeat only byte for byte: a path spelled with a
    /// precomposed accent names another file than one spelled with it decomposed.
    func distinctFiles(of comparison: RevisionComparison) -> [DistinctFile] {
        var positions: [FilePaths: Int] = [:]
        var files: [DistinctFile] = []
        for file in comparison.files {
            let key = FilePaths(old: file.old.map { ExactPath($0.path) }, new: file.new.map { ExactPath($0.path) })
            if let position = positions[key] {
                files[position].ignoredRepeats += 1
            } else {
                positions[key] = files.count
                files.append(DistinctFile(comparison: file, ignoredRepeats: 0))
            }
        }
        return files
    }

    /// Assigns each change to the first file it ends up in, or for a removal the first file it was removed from.
    static func group(_ changes: [EntityChange], by files: [FileComparison]) -> [[EntityChange]] {
        var firstByNewPath: [ExactPath: Int] = [:]
        var firstByOldPath: [ExactPath: Int] = [:]
        for (index, file) in files.enumerated().reversed() {
            if let path = file.new?.path {
                firstByNewPath[ExactPath(path)] = index
            }
            if let path = file.old?.path {
                firstByOldPath[ExactPath(path)] = index
            }
        }
        var changesByFile = [[EntityChange]](repeating: [], count: files.count)
        for change in changes {
            guard let destination = (change.new?.path ?? change.old?.path).map(ExactPath.init) else { continue }
            let removedFrom = change.new == nil ? firstByOldPath[destination] : nil
            if let index = [firstByNewPath[destination], removedFrom].compactMap(\.self).min() {
                changesByFile[index].append(change)
            }
        }
        return changesByFile
    }

    private struct FilePaths: Hashable {
        let old: ExactPath?
        let new: ExactPath?
    }
}

/// One side of a compared file after parsing: its entities without flow graphs, or the diagnostic that explains
/// why it has none.
struct ParsedSource: Sendable {
    let analysis: SourceFileAnalysis?
    let diagnostics: [AnalysisDiagnostic]

    /// The side's diagnostics followed by the flow diagnostics of its entities, in source order.
    ///
    /// Only the callables that changed have flow graphs built, so only they can report a skipped graph. Before 0.4,
    /// every callable over a flow limit did, including unchanged ones; a revision analysis no longer reports those,
    /// while `SourceAnalyzer.analyze` still builds, and reports, every callable's graph.
    func diagnostics(adding flowDiagnostics: [StableID: AnalysisDiagnostic]) -> [AnalysisDiagnostic] {
        guard !flowDiagnostics.isEmpty, let analysis else { return diagnostics }
        return diagnostics + analysis.entities.compactMap { flowDiagnostics[$0.id] }
    }
}

/// A file to analyze, and how many repeats of its pair of paths the comparison listed after it.
struct DistinctFile: Sendable {
    let comparison: FileComparison
    var ignoredRepeats: Int
}

struct ParsedFile: Sendable {
    let comparison: FileComparison
    let old: ParsedSource
    let new: ParsedSource
    /// The number of later comparisons of the same pair of paths that were not analyzed.
    var ignoredRepeats = 0

    /// Whether a side the comparison has could not be analyzed. That side's entities are unknown, and matching the
    /// other side's alone would list each of them as added or removed, so neither side's entities are matched: the
    /// file reports its error and no change.
    var failedOnEitherSide: Bool {
        comparison.old != nil && old.analysis == nil || comparison.new != nil && new.analysis == nil
    }

    /// A warning that the comparison listed this file's pair of paths more than once, if it did.
    var repeatDiagnostic: AnalysisDiagnostic? {
        guard ignoredRepeats > 0 else { return nil }
        let noun = ignoredRepeats == 1 ? "comparison" : "comparisons"
        return AnalysisDiagnostic(
            severity: .warning,
            code: .unsupportedConstruct,
            message: "Ignored \(ignoredRepeats) repeated \(noun) of \(comparison.path); each pair of paths is analyzed once.",
            path: comparison.path
        )
    }
}

/// A changed callable that needs a function delta, with the languages of its sides and the file it belongs to.
struct FlowRequest: Sendable {
    let fileIndex: Int
    let change: EntityChange
    let oldLanguage: SourceLanguage?
    let newLanguage: SourceLanguage?
    let oldRustFacts: RustModules.FileFacts?
    let newRustFacts: RustModules.FileFacts?
}

/// A revision after triage: every change, each file's changes, and the changes that need a function delta.
struct TriagedRevision: Sendable {
    let comparison: RevisionComparison
    let files: [ParsedFile]
    let changes: [EntityChange]
    /// The changes of each file in `files`, by index.
    let fileChanges: [[EntityChange]]
    let flowRequests: [FlowRequest]
    /// The target side of each file by the bytes of its path, for resolving concern type scopes.
    let targetAnalyses: [ExactPath: SourceFileAnalysis]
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
