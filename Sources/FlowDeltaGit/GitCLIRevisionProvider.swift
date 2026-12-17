import FlowDeltaCore
import Foundation
#if canImport(OSLog)
    import OSLog
#endif

public enum GitRevisionProviderError: Error, Equatable, Sendable, CustomStringConvertible {
    case repositoryNotFound(String)
    case gitFailed(arguments: [String], status: Int32, message: String)
    case invalidUTF8(context: String)
    case unsupportedSourcePath(String)
    case malformedNameStatus
    case changedFileLimitExceeded(limit: Int, actual: Int)
    case blobLimitExceeded(path: String, limit: Int, actual: Int)
    /// Two revisions share no history, so a three-dot range has no merge base.
    case noMergeBase(first: String, second: String)
    /// A working tree file could not be read, typically because it changed after git listed it.
    case workingTreeFileUnreadable(path: String, reason: String)

    public var description: String {
        switch self {
        case let .repositoryNotFound(path):
            "Git repository not found at \(path)."
        case let .gitFailed(arguments, status, message):
            "git \(arguments.joined(separator: " ")) failed with status \(status): \(message)"
        case let .invalidUTF8(context):
            "Git returned non-UTF-8 data for \(context)."
        case let .unsupportedSourcePath(path):
            "Unsupported source path passed through revision filtering: \(path)."
        case .malformedNameStatus:
            "Git returned malformed NUL-delimited name-status data."
        case let .changedFileLimitExceeded(limit, actual):
            "Revision changes \(actual) files, exceeding the limit of \(limit)."
        case let .blobLimitExceeded(path, limit, actual):
            "Blob \(path) is \(actual) bytes, exceeding the limit of \(limit)."
        case let .noMergeBase(first, second):
            "There is no common ancestor between \(first) and \(second)."
        case let .workingTreeFileUnreadable(path, reason):
            "Could not read \(path) from the working tree: \(reason)"
        }
    }
}

/// Loads revision comparisons by running the git command-line tool.
///
/// A comparison runs `rev-parse` for each commit, one `diff --raw` for the change list, one `cat-file --batch` for
/// every blob, and one `diff -U0` per file, eight at a time, but for the files whose own command would diff the whole
/// comparison, which share one run of that diff. Blobs are read raw, without textconv, and working tree
/// files as they are on disk, without clean filters. A comparison with the index or the working tree first copies
/// the index, and every later command reads the copy, so a file staged or unstaged meanwhile changes none of its
/// reads. A split index is copied whole, so the copy needs no shared index, which git may remove meanwhile.
public struct GitCLIRevisionProvider: RevisionSpecProvider, Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "Git")
    public let executableURL: URL
    private let environment: [String: String]?

    public init(executableURL: URL = URL(fileURLWithPath: "/usr/bin/git")) {
        self.init(executableURL: executableURL, environment: nil)
    }

    /// Runs git with `environment` instead of this process's. Without an executable, git is found with
    /// `discoverExecutable(environment:)`.
    package init(executableURL: URL? = nil, environment: [String: String]?) {
        self.executableURL = executableURL
            ?? Self.discoverExecutable(environment: environment ?? ProcessInfo.processInfo.environment)
        self.environment = environment
    }

    private var runner: GitCommandRunner {
        GitCommandRunner(executableURL: executableURL, environment: environment)
    }

    public func comparison(
        repositoryURL: URL,
        base: String,
        target: String,
        limits: AnalysisLimits = .default
    ) async throws -> RevisionComparison {
        try await comparison(repositoryURL: repositoryURL, spec: .commits(base, target), limits: limits)
    }

    public func comparison(
        repositoryURL: URL,
        spec: RevisionSpec,
        limits: AnalysisLimits = .default
    ) async throws -> RevisionComparison {
        let repositoryURL = repositoryURL.standardizedFileURL
        try Self.requireDirectory(repositoryURL)
        var runner = runner
        let plan = try await GitComparisonPlan.resolve(spec, runner: runner, repositoryURL: repositoryURL)
        let index = try await plan.readsIndex ? GitIndexCopy.capture(runner: runner, topLevel: plan.topLevel) : nil
        defer { index?.remove() }
        runner.indexFile = index?.file
        let changes = try await plan.changes(runner: runner)
        guard changes.count <= limits.maximumChangedFiles else {
            throw GitRevisionProviderError.changedFileLimitExceeded(
                limit: limits.maximumChangedFiles,
                actual: changes.count
            )
        }
        let files = try await plan.fileComparisons(for: changes, runner: runner, limit: limits.maximumBlobBytes)

        let base = plan.base.identity.value
        let target = plan.target.identity.value
        Self.logger.notice(
            "Loaded \(files.count) changed source files from \(base, privacy: .public) to \(target, privacy: .public)"
        )
        return RevisionComparison(base: plan.base.identity, target: plan.target.identity, files: files)
    }

    private static func requireDirectory(_ url: URL) throws {
        let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey])
        guard values?.isDirectory == true else {
            throw GitRevisionProviderError.repositoryNotFound(url.path)
        }
    }
}

public extension GitCLIRevisionProvider {
    /// Returns the full object ID of the best common ancestor of two commit-ishes, as `git merge-base` finds it.
    func mergeBase(repositoryURL: URL, _ first: String, _ second: String) async throws -> String {
        let repositoryURL = repositoryURL.standardizedFileURL
        try Self.requireDirectory(repositoryURL)
        return try await runner.mergeBase(first, second, in: repositoryURL, context: "merge base")
    }

    /// Finds the git executable: `FLOWDELTA_GIT` when it is set, then the first executable `git` in an absolute `PATH`
    /// directory, then `/usr/bin/git`.
    static func discoverExecutable(environment: [String: String]) -> URL {
        if let configured = environment["FLOWDELTA_GIT"], !configured.isEmpty {
            return URL(fileURLWithPath: configured)
        }
        let directories = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }
        for directory in directories {
            let candidate = URL(fileURLWithPath: String(directory), isDirectory: true)
                .appendingPathComponent("git", isDirectory: false)
            let isDirectory = (try? candidate.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]))?
                .isDirectory == true
            if !isDirectory, FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return URL(fileURLWithPath: "/usr/bin/git")
    }
}
