/// A problem applying coverage to a changed file. Coverage diagnostics live in the coverage document, not in the
/// analysis report, because `DiagnosticCode` is a closed set hosts switch over.
public struct CoverageDiagnostic: Codable, Hashable, Sendable, Identifiable {
    public enum Code: String, Codable, CaseIterable, Sendable {
        /// No coverage file matches the changed file, or only by its file name, which `coveragePaths` then lists.
        case unmatchedFile
        /// More than one coverage file matches the changed file, or one coverage file matches it and another changed
        /// file equally well.
        case ambiguousFile
        /// The coverage was recorded for other source than the target file: it names a line past the end of the
        /// target text, its revision is not the report's target, its source digest is not the target text's, or a
        /// line's checksum is not the target line's. The message names the first of these checks to fail.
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

    /// The diagnostic for a changed file that ties with `otherCount` others on one coverage file. `otherPaths` names
    /// some of them, sorted; the message counts the rest, so it stays short however many files tie.
    static func ambiguous(
        _ path: String,
        coveragePaths: [String],
        otherPaths: [String],
        otherCount: Int
    ) -> CoverageDiagnostic {
        let others = otherCount > otherPaths.count
            ? "\(otherCount) other changed files equally (\(listed(otherPaths)) and \(otherCount - otherPaths.count) more)"
            : "\(listed(otherPaths)) equally"
        return CoverageDiagnostic(
            code: .ambiguousFile,
            path: path,
            coveragePaths: coveragePaths,
            message: "Coverage for \(listed(coveragePaths)) matches \(path) and \(others), so their changes have "
                + "unknown coverage."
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

    static func staleRevision(
        _ path: String,
        coveragePaths: [String],
        recorded: RevisionIdentity,
        target: RevisionIdentity
    ) -> CoverageDiagnostic {
        CoverageDiagnostic(
            code: .staleFile,
            path: path,
            coveragePaths: coveragePaths,
            message: "Coverage for \(path) (\(listed(coveragePaths))) was recorded at \(named(recorded)), but the "
                + "target is \(named(target)). The coverage is stale, so the file's changes have unknown coverage."
        )
    }

    static func staleDigest(_ path: String, coveragePaths: [String]) -> CoverageDiagnostic {
        CoverageDiagnostic(
            code: .staleFile,
            path: path,
            coveragePaths: coveragePaths,
            message: "Coverage for \(path) (\(listed(coveragePaths))) was recorded for source whose digest differs "
                + "from the file's at the target revision. The coverage is stale, so the file's changes have unknown "
                + "coverage."
        )
    }

    static func staleChecksum(_ path: String, coveragePaths: [String], line: Int) -> CoverageDiagnostic {
        CoverageDiagnostic(
            code: .staleFile,
            path: path,
            coveragePaths: coveragePaths,
            message: "Coverage for \(path) (\(listed(coveragePaths))) records a checksum for line \(line + 1) that "
                + "differs from the line's at the target revision. The coverage is stale, so the file's changes have "
                + "unknown coverage."
        )
    }

    /// `the index`, `the working tree`, or `revision <value>`, or for revisions merged from several runs,
    /// `several revisions (<each>)`.
    private static func named(_ revision: RevisionIdentity) -> String {
        let revisions = revision.value.split(separator: ",", omittingEmptySubsequences: false)
        guard revisions.count > 1 else {
            switch revision {
            case .index: return "the index"
            case .workingTree: return "the working tree"
            default: return "revision \(revision.value)"
            }
        }
        return "several revisions (\(revisions.map { named(RevisionIdentity(String($0))) }.joined(separator: ", ")))"
    }

    /// The most paths a message names; it counts the rest, so it stays short however many paths tie.
    static let listedPaths = 3

    /// `paths` in order, as a message names them: the first `listedPaths`, then how many more there are. A
    /// changed file can tie on as many coverage files as end with its path, so the full list stays in
    /// `coveragePaths`.
    private static func listed(_ paths: [String]) -> String {
        let sorted = paths.sorted()
        let named = sorted.prefix(listedPaths).joined(separator: ", ")
        return sorted.count > listedPaths ? "\(named) and \(sorted.count - listedPaths) more" : named
    }
}
