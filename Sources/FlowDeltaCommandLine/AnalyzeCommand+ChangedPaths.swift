@preconcurrency import ArgumentParser
import Dispatch
import FlowDeltaCore
import FlowDeltaGit
import Foundation

/// What the range formats need from the repository beyond the report.
struct RevisionPaths: Equatable {
    /// The absolute directory `codeql-ranges` joins paths to, or nil when it is unknown.
    var sourceRoot: String?
    /// The target paths the revision added, modified or renamed to, whatever their language, sorted. Deleted paths
    /// are left out.
    var changedPaths: [String] = []
}

extension AnalyzeCommand {
    /// The source root and changed paths for `report`'s range outputs. Git runs only when a range format is written
    /// and the report is a new analysis, and its time is the `changedPaths` stage of `timings`. A saved report has
    /// only `--ranges-root` and no other changed paths.
    func revisionPaths(
        for report: RevisionFlowDeltaReport,
        context: CommandContext,
        timings: inout StageTimings
    ) throws -> RevisionPaths {
        var paths = RevisionPaths()
        if let root = output.formats.rangesRoot {
            paths.sourceRoot = context.fileURL(root, isDirectory: true).path
        }
        guard self.report == nil, output.plannedOutputs.contains(where: \.format.listsRanges) else { return paths }
        return try timings.measure("changedPaths") { [paths] in
            try readPaths(for: report, context: context, into: paths)
        }
    }

    /// `paths` with the root and changed paths git reads for `report`.
    private func readPaths(
        for report: RevisionFlowDeltaReport,
        context: CommandContext,
        into paths: RevisionPaths
    ) throws -> RevisionPaths {
        var paths = paths
        let git = GitPathReader(context: context, repositoryURL: repository.repositoryURL(in: context))
        let topLevel = try git.topLevel()
        if paths.sourceRoot == nil, output.writes(.codeqlRanges) {
            guard let topLevel else {
                throw ValidationError("codeql-ranges needs --ranges-root: the repository has no working tree.")
            }
            paths.sourceRoot = topLevel.path
        }
        paths.changedPaths = try git.changedPaths(from: report.base, to: report.target, topLevel: topLevel)
        return paths
    }
}

/// Reads with git what a revision comparison leaves out: the repository's top level, and the paths a revision
/// changed in languages FlowDelta does not analyze.
struct GitPathReader {
    let executableURL: URL
    let environment: [String: String]
    let repositoryURL: URL

    /// A reader that runs the git `context`'s environment names (`FLOWDELTA_GIT`, then `PATH`), without prompts,
    /// optional locks or localized messages.
    init(context: CommandContext, repositoryURL: URL) {
        executableURL = GitCLIRevisionProvider.discoverExecutable(environment: context.environment)
        var environment = context.environment
        environment["LC_ALL"] = "C"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        self.environment = environment
        self.repositoryURL = repositoryURL
    }

    /// The working tree's top level, or nil for a repository without one, such as a bare repository.
    func topLevel() throws -> URL? {
        let result = try run(["rev-parse", "--show-toplevel"], in: repositoryURL)
        guard result.status == 0, var path = String(bytes: result.output, encoding: .utf8) else { return nil }
        if path.hasSuffix("\n") {
            path.removeLast()
        }
        return path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
    }

    /// The paths that differ from `base` to `target`, by their target path: added, modified and type-changed
    /// files and the new paths of renamed ones. A commit compared with the working tree also lists untracked files
    /// that are not ignored. Submodules are left out.
    func changedPaths(
        from base: RevisionIdentity,
        to target: RevisionIdentity,
        topLevel: URL?
    ) throws -> [String] {
        var arguments = [
            "diff", "--name-only", "-z", "--no-relative", "--no-renames", "--diff-filter=AMT",
            "--ignore-submodules=all", "--no-ext-diff", "--no-textconv"
        ]
        switch (base, target) {
        case (.index, .workingTree):
            break
        case (_, .index):
            arguments += ["--cached", base.value]
        case (_, .workingTree):
            arguments.append(base.value)
        default:
            arguments += [base.value, target.value]
        }
        let directory = topLevel ?? repositoryURL
        var paths = try Self.paths(require(arguments + ["--"], in: directory))
        if target == .workingTree, base != .index {
            let untracked = try require(["ls-files", "-z", "--others", "--exclude-standard"], in: directory)
            paths += Self.paths(untracked).filter { !$0.hasSuffix("/") }
        }
        return Array(Set(paths)).sorted()
    }

    /// The NUL-terminated paths in `output`. A path that is not UTF-8 is left out: no report path could name it.
    private static func paths(_ output: Data) -> [String] {
        output.split(separator: 0).compactMap { String(bytes: $0, encoding: .utf8) }
    }

    /// Runs git and returns its output, throwing when it fails.
    private func require(_ arguments: [String], in directory: URL) throws -> Data {
        let result = try run(arguments, in: directory)
        guard result.status == 0 else {
            throw GitRevisionProviderError.gitFailed(
                arguments: arguments,
                status: result.status,
                message: result.errorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return result.output
    }

    /// Runs git in `directory` with an empty standard input, reading its error output alongside its output so
    /// neither pipe can fill and stall it.
    private func run(
        _ arguments: [String],
        in directory: URL
    ) throws -> (status: Int32, output: Data, errorOutput: String) {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["-C", directory.path] + arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let errorOutput = BackgroundRead(errors.fileHandleForReading)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let message = String(bytes: errorOutput.wait(), encoding: .utf8) ?? "git wrote an error that is not UTF-8"
        return (process.terminationStatus, data, message)
    }
}

/// Reads a file handle to its end on another thread.
private final class BackgroundRead: @unchecked Sendable {
    private let finished = DispatchSemaphore(value: 0)
    private var data = Data()

    init(_ handle: FileHandle) {
        DispatchQueue.global().async { [self] in
            data = handle.readDataToEndOfFile()
            finished.signal()
        }
    }

    /// Waits for the end of the file and returns everything read.
    func wait() -> Data {
        finished.wait()
        return data
    }
}
