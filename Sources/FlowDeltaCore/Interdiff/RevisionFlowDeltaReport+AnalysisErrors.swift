package extension RevisionFlowDeltaReport {
    /// The errors the report's analysis recorded, for the revision or one of its files, such as a file it could not
    /// parse or a function whose flow it could not build, in report order and each once: an analysis lists a file's
    /// errors both on the file and on the report. Each message starts with `label` and a colon, such as
    /// `Previous iteration: Could not analyze Big.swift: …`, so a document that compares several reports says which
    /// analysis failed.
    func analysisErrors(labeled label: String) -> [AnalysisDiagnostic] {
        var seen = Set<StableID>()
        return (diagnostics + files.flatMap(\.diagnostics)).compactMap { error in
            guard error.severity == .error, seen.insert(error.id).inserted else { return nil }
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
