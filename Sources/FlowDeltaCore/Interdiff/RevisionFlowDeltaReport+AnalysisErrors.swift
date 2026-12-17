package extension RevisionFlowDeltaReport {
    /// The errors the report's analysis recorded, for the revision or one of its files, such as a file it could not
    /// parse or a function whose flow it could not build, in report order. An analysis lists a file's errors both on
    /// the file and on the report, so errors with the same code, path, range and message are kept once; the same
    /// message
    /// elsewhere is another error. Each message starts with `label` and a colon, such as
    /// `Previous iteration: Could not analyze Big.swift: …`, so a document that compares several reports says which
    /// analysis failed.
    func analysisErrors(labeled label: String) -> [AnalysisDiagnostic] {
        var seen = Set<ErrorPlace>()
        return (diagnostics + files.flatMap(\.diagnostics)).compactMap { error in
            let place = ErrorPlace(
                code: error.code,
                path: error.path.map(ExactPath.init),
                range: error.range,
                message: error.message
            )
            guard error.severity == .error, seen.insert(place).inserted else { return nil }
            return AnalysisDiagnostic(
                severity: error.severity,
                code: error.code,
                message: "\(label): \(error.message)",
                path: error.path,
                range: error.range
            )
        }
    }
}

/// What makes two analysis errors the same error. Paths are the same only byte for byte, so the errors of two files
/// whose paths differ only in how an accent is composed are two errors.
private struct ErrorPlace: Hashable {
    let code: DiagnosticCode
    let path: ExactPath?
    let range: SourceRange?
    let message: String
}

package extension AnalysisDiagnostic {
    /// Whether this is the error of a file whose analysis failed as a whole, such as a file that could not be
    /// parsed: an error with a path and no range. An error inside a file, such as a function whose flow could not be
    /// built, has the function's range.
    var failsItsFile: Bool {
        severity == .error && path != nil && range == nil
    }
}

package extension FileFlowDelta {
    /// Whether the file's analysis failed on either side, so what it changes is unknown: the report lists the
    /// error and none of its entities' changes.
    var analysisFailed: Bool {
        diagnostics.contains(where: \.failsItsFile)
    }
}

/// Paths whose changes are unverified, including both sides of a rename and failures saved only on the report.
///
/// A path is unverified byte for byte, as git tells files apart: when a file fails, a file whose path differs only in
/// how an accent is composed stays verified.
package struct FailedAnalysisFiles: Sendable {
    private let paths: Set<ExactPath>

    package init(files: [FileFlowDelta], diagnostics: [AnalysisDiagnostic] = []) {
        let reported = Set(diagnostics.filter(\.failsItsFile).compactMap { $0.path.map(ExactPath.init) })
        paths = files.reduce(into: reported) { paths, file in
            let sides = [file.comparison.old?.path, file.comparison.new?.path].compactMap { $0.map(ExactPath.init) }
            if file.analysisFailed || !reported.isDisjoint(with: sides) {
                paths.formUnion(sides)
            }
        }
    }

    package func contains(path: String) -> Bool {
        paths.contains(ExactPath(path))
    }

    package func contains(_ file: FileFlowDelta) -> Bool {
        [file.comparison.old?.path, file.comparison.new?.path].compactMap(\.self).contains(where: contains(path:))
    }

    package func contains(_ change: EntityChange) -> Bool {
        [change.old?.path, change.new?.path].compactMap(\.self).contains(where: contains(path:))
    }

    package func analyzed(in files: [FileFlowDelta]) -> [FileFlowDelta] {
        guard !paths.isEmpty else { return files }
        return files.compactMap { file in
            guard !contains(file) else { return nil }
            let changes = file.entityChanges.filter { !contains($0) }
            let functions = file.functionDeltas.filter { !contains($0.entityChange) }
            if changes.count == file.entityChanges.count, functions.count == file.functionDeltas.count {
                return file
            }
            return FileFlowDelta(
                comparison: file.comparison,
                entityChanges: changes,
                functionDeltas: functions,
                diagnostics: file.diagnostics
            )
        }
    }

    package func forRegrouping(_ report: RevisionFlowDeltaReport) -> RevisionFlowDeltaReport {
        guard !paths.isEmpty else { return report }
        let excluded = report.entityChanges.filter(contains)
        let identities = CallNodeIdentity(report)
        let excludedCalls = Set(excluded.compactMap(identities.node(for:)))
        let graph = report.callGraph.map { graph in
            let nodes = graph.nodes.filter { node in
                !excludedCalls.contains(node.id) && !(node.path.map(contains(path:)) ?? false)
            }
            let included = Set(nodes.map(\.id))
            return CallGraph(
                nodes: nodes,
                edges: graph.edges.filter { included.contains($0.caller) && included.contains($0.callee) }
            )
        }
        var scopes = report.concernTypeScopes?.filter { !contains(path: $0.key) }
        for change in excluded {
            if let entity = change.new {
                scopes?[entity.path]?[entity.body.id.rawValue] = nil
            }
        }
        return RevisionFlowDeltaReport(
            base: report.base,
            target: report.target,
            files: analyzed(in: report.files),
            callGraph: graph,
            diagnostics: report.diagnostics,
            concerns: nil,
            concernTypeScopes: scopes,
            concernScopeVersion: report.concernScopeVersion
        )
    }
}

/// The files whose analysis failed in either of two reports, such as two branches or two iterations of one, whose
/// changes there are unknown rather than absent. A file is its path's bytes, so two files whose paths differ only in
/// how an accent is composed are two files.
package struct UnanalyzedFiles: Sendable {
    private struct File {
        let code: DiagnosticCode
        var inFirst = false
        var inSecond = false
    }

    /// The files by path.
    private var files: [ExactPath: File] = [:]
    /// Both paths of each file.
    private var paths: Set<ExactPath> = []

    package init(_ first: RevisionFlowDeltaReport, _ second: RevisionFlowDeltaReport) {
        for (report, isFirst) in [(first, true), (second, false)] {
            for file in report.files {
                guard let error = file.diagnostics.first(where: \.failsItsFile) else { continue }
                let path = ExactPath(file.comparison.path)
                var entry = files[path] ?? File(code: error.code)
                if isFirst {
                    entry.inFirst = true
                } else {
                    entry.inSecond = true
                }
                files[path] = entry
                paths
                    .formUnion([file.comparison.old?.path, file.comparison.new?.path]
                        .compactMap { $0.map(ExactPath.init) })
            }
        }
    }

    /// Whether either side of `change` is in one of the files.
    package func contains(_ change: EntityChange) -> Bool {
        [change.old?.path, change.new?.path].contains { $0.map { paths.contains(ExactPath($0)) } ?? false }
    }

    /// A warning for each file, in path order, with the code of its error and the message `message` makes from its
    /// path and the report it failed in: `reports.first`, `reports.second` or, when it failed in both,
    /// `reports.both`.
    package func notes(
        reports: (first: String, second: String, both: String),
        message: (_ path: String, _ report: String) -> String
    ) -> [AnalysisDiagnostic] {
        files.keys.sorted().compactMap { path in
            guard let file = files[path] else { return nil }
            let report = file.inFirst && file.inSecond ? reports.both : file.inFirst ? reports.first : reports.second
            return AnalysisDiagnostic(
                severity: .warning,
                code: file.code,
                message: message(path.path, report),
                path: path.path
            )
        }
    }
}
