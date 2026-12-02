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
    /// The absolute directory `codeql-ranges` joins paths to: `--ranges-root`, or else the repository's top level,
    /// which git finds before any revision is loaded so a repository without one fails first. Nil when no output is
    /// `codeql-ranges`; `validate()` already requires `--ranges-root` with `--report`.
    func sourceRoot(context: CommandContext) throws -> String? {
        if let root = output.formats.rangesRoot {
            return context.fileURL(root, isDirectory: true).path
        }
        guard report == nil, output.writes(.codeqlRanges) else { return nil }
        let git = GitPathReader(context: context, repositoryURL: repository.repositoryURL(in: context))
        guard let topLevel = try git.topLevel() else {
            throw ValidationError("codeql-ranges needs --ranges-root: the repository has no working tree.")
        }
        return topLevel.path
    }

    /// `sourceRoot` and the paths git says `report`'s revisions changed, for the range formats; git runs only when
    /// one is written. For a saved report that git cannot compare here, such as one of the index or the working
    /// tree, or one read outside its repository, standard error gets a warning and the ranges cover only the files
    /// the report lists.
    func revisionPaths(
        for report: RevisionFlowDeltaReport,
        sourceRoot: String?,
        context: CommandContext
    ) throws -> RevisionPaths {
        var paths = RevisionPaths(sourceRoot: sourceRoot)
        guard output.plannedOutputs.contains(where: \.format.listsRanges) else { return paths }
        let git = GitPathReader(context: context, repositoryURL: repository.repositoryURL(in: context))
        guard self.report != nil else {
            paths.changedPaths = try git.changedPaths(from: report.base, to: report.target)
            return paths
        }
        let workingStates: Set<RevisionIdentity> = [.index, .workingTree]
        guard !workingStates.contains(report.base), !workingStates.contains(report.target) else {
            Self.warnOfMissingPaths(
                "the report compares the index or the working tree, which may have changed since",
                context: context
            )
            return paths
        }
        do {
            paths.changedPaths = try git.changedPaths(from: report.base, to: report.target)
        } catch {
            Self.warnOfMissingPaths(
                "git could not list the paths its revisions changed in \(git.repositoryURL.path)",
                context: context
            )
        }
        return paths
    }

    /// Warns on standard error that the ranges leave out files the report does not list, because of `reason`.
    private static func warnOfMissingPaths(_ reason: String, context: CommandContext) {
        try? context.standardError.write(
            "Warning: The ranges leave out changed files FlowDelta cannot parse, because \(reason).\n"
        )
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

    /// The paths that differ from `base` to `target`, by their target path relative to the top level: added,
    /// modified and type-changed files and the new paths of renamed ones. A commit compared with the working tree
    /// also lists untracked files that are not ignored. Submodules are left out. The revisions follow
    /// `--end-of-options`, so a saved report cannot pass git an option as a revision.
    func changedPaths(from base: RevisionIdentity, to target: RevisionIdentity) throws -> [String] {
        var arguments = [
            "diff", "--name-only", "-z", "--no-relative", "--no-renames", "--diff-filter=AMT",
            "--ignore-submodules=all", "--no-ext-diff", "--no-textconv"
        ]
        switch (base, target) {
        case (.index, .workingTree):
            break
        case (_, .index):
            arguments += ["--cached", "--end-of-options", base.value]
        case (_, .workingTree):
            arguments += ["--end-of-options", base.value]
        default:
            arguments += ["--end-of-options", base.value, target.value]
        }
        var paths = try Self.paths(require(arguments + ["--"], in: repositoryURL))
        if target == .workingTree, base != .index {
            // `ls-files` lists only what is under the directory it runs in.
            let topLevel = try topLevel() ?? repositoryURL
            let untracked = try require(["ls-files", "-z", "--others", "--exclude-standard"], in: topLevel)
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
