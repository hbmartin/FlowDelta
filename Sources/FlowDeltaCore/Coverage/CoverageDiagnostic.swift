/// A problem applying coverage to a changed file. Coverage diagnostics live in the coverage document, not in the
/// analysis report, because `DiagnosticCode` is a closed set hosts switch over.
public struct CoverageDiagnostic: Codable, Hashable, Sendable, Identifiable {
    public enum Code: String, Codable, CaseIterable, Sendable {
        /// No coverage file matches the changed file, or only by its file name, which `coveragePaths` then lists.
        case unmatchedFile
        /// More than one coverage file matches the changed file, or one coverage file matches it and another changed
        /// file equally well.
        case ambiguousFile
        /// The coverage names a line past the end of the target file, so it was recorded for other source.
        case staleFile
    }

    public let id: StableID
    public let severity: DiagnosticSeverity
    public let code: Code
    /// The repository-relative target path.
    public let path: String
    /// The coverage paths involved, sorted.
    public let coveragePaths: [String]
    public let message: String

    public init(
        severity: DiagnosticSeverity = .warning,
        code: Code,
        path: String,
        coveragePaths: [String] = [],
        message: String
    ) {
        id = StableID(namespace: "coverage-diagnostic", components: [code.rawValue, path, message])
        self.severity = severity
        self.code = code
        self.path = path
        self.coveragePaths = coveragePaths.sorted()
        self.message = message
    }

    static func unmatched(_ path: String) -> CoverageDiagnostic {
        CoverageDiagnostic(
            code: .unmatchedFile,
            path: path,
            message: "No coverage file matches \(path), so its changes have unknown coverage."
        )
    }

    static func ambiguous(_ path: String, coveragePaths: [String]) -> CoverageDiagnostic {
        CoverageDiagnostic(
            code: .ambiguousFile,
            path: path,
            coveragePaths: coveragePaths,
            message: "\(coveragePaths.count) coverage files match \(path) (\(listed(coveragePaths))), so its changes "
                + "have unknown coverage. A coverage root can choose between them."
        )
    }

    static func ambiguous(_ path: String, coveragePaths: [String], otherPaths: [String]) -> CoverageDiagnostic {
        CoverageDiagnostic(
            code: .ambiguousFile,
            path: path,
            coveragePaths: coveragePaths,
            message: "Coverage for \(listed(coveragePaths)) matches \(path) and \(listed(otherPaths)) equally, so "
                + "their changes have unknown coverage."
        )
    }

    static func nameOnly(_ path: String, coveragePaths: [String]) -> CoverageDiagnostic {
        CoverageDiagnostic(
            code: .unmatchedFile,
            path: path,
            coveragePaths: coveragePaths,
            message: "Only the file name of \(path) matches coverage (\(listed(coveragePaths))), which is too little "
                + "to tell files apart, so its changes have unknown coverage. A coverage root can match it."
        )
    }

    static func stale(_ path: String, coveragePaths: [String], line: Int, lineCount: Int) -> CoverageDiagnostic {
        CoverageDiagnostic(
            code: .staleFile,
            path: path,
            coveragePaths: coveragePaths,
            message: "Coverage for \(path) (\(listed(coveragePaths))) records line \(line + 1), but the file has "
                + "\(lineCount) line\(lineCount == 1 ? "" : "s") at the target revision. The coverage is stale, so "
                + "the file's changes have unknown coverage."
        )
    }

    private static func listed(_ paths: [String]) -> String {
        paths.sorted().joined(separator: ", ")
    }
}
