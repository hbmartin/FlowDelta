package extension RevisionFlowDeltaReport {
    /// The errors the report's analysis recorded, for the revision or one of its files, such as a file it could not
    /// parse or a function whose flow it could not build, in report order. An analysis lists a file's errors both on
    /// the file and on the report, so errors with the same path, range and message are kept once; the same message
    /// elsewhere is another error. Each message starts with `label` and a colon, such as
    /// `Previous iteration: Could not analyze Big.swift: …`, so a document that compares several reports says which
    /// analysis failed.
    func analysisErrors(labeled label: String) -> [AnalysisDiagnostic] {
        var seen = Set<ErrorPlace>()
        return (diagnostics + files.flatMap(\.diagnostics)).compactMap { error in
            let place = ErrorPlace(path: error.path, range: error.range, message: error.message)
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

/// What makes two analysis errors the same error.
private struct ErrorPlace: Hashable {
    let path: String?
    let range: SourceRange?
    let message: String
}
