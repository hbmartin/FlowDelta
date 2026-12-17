import FlowDeltaCore
import Foundation
import XCTest

/// What a process printed and how it exited.
struct StackProcessResult {
    let status: Int32
    let output: String
    let error: String
}

/// A Git repository in a temporary directory for running generated stack scripts, removed when released.
///
/// FlowDeltaGitTests has a shared `TemporaryGitRepository`, but that target does not depend on FlowDeltaExport, so the
/// stack script tests keep a small repository helper of their own.
final class StackScratchRepository {
    /// Holds the repository, scripts and stand-in tools.
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlowDeltaStackTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try git("init", "-q")
        try git("config", "user.name", "FlowDelta Tests")
        try git("config", "user.email", "flowdelta@example.invalid")
        try git("config", "commit.gpgsign", "false")
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    var url: URL {
        directory.appendingPathComponent("repository", isDirectory: true)
    }

    /// Replaces the tracked files with `files`, commits them and returns the commit ID.
    @discardableResult
    func commit(_ files: [String: String], message: String) throws -> String {
        try git("rm", "-q", "-r", "--ignore-unmatch", ".")
        for (path, text) in files.sorted(by: { $0.key < $1.key }) {
            try write(text, to: path)
        }
        try git("add", "-A")
        try git("commit", "-q", "-m", message)
        return try git("rev-parse", "HEAD")
    }

    /// Commits `files`, each a path and its text, as the whole tree, and returns the commit ID.
    ///
    /// Only the index is written, so the working tree is left as it is, and the paths reach git byte for byte on its
    /// standard input: a file system such as APFS holds one file for two names that differ only in how an accent is
    /// composed. Git on macOS also precomposes the accents of the paths it is given, by default, so the repository
    /// stops doing that, as git elsewhere never does, and a script's decomposed path stays decomposed.
    @discardableResult
    func commitTree(_ files: [(path: String, text: String)], message: String) throws -> String {
        try git("config", "core.precomposeunicode", "false")
        var entries = Data()
        for file in files {
            let blob = try git(["hash-object", "-w", "--stdin"], input: Data(file.text.utf8))
            entries += Data("100644 \(blob)\t".utf8) + Data(file.path.utf8) + Data([0])
        }
        try git("read-tree", "--empty")
        try git(["update-index", "-z", "--index-info"], input: entries)
        try git("commit", "-q", "--allow-empty", "-m", message)
        return try git("rev-parse", "HEAD")
    }

    func write(_ text: String, to path: String) throws {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    func read(_ path: String) throws -> String {
        try String(contentsOf: url.appendingPathComponent(path), encoding: .utf8)
    }

    func files(at revision: String) throws -> [String] {
        try git("ls-tree", "-r", "--name-only", "-z", revision).split(separator: "\0").map(String.init).sorted()
    }

    func show(_ revision: String, _ path: String) throws -> String {
        let result = try execute("/usr/bin/git", ["show", "\(revision):\(path)"])
        XCTAssertEqual(result.status, 0, result.error)
        return result.output
    }

    /// The local branches whose names start with `prefix/`, sorted.
    func branches(under prefix: String) throws -> [String] {
        try git("branch", "--list", "--format=%(refname:short)", "\(prefix)/*")
            .split(separator: "\n").map(String.init).sorted()
    }

    /// Runs git in the repository and returns its trimmed standard output.
    @discardableResult
    func git(_ arguments: String...) throws -> String {
        try git(arguments)
    }

    /// Runs git in the repository with `input` on its standard input, and returns its trimmed standard output.
    @discardableResult
    func git(_ arguments: [String], input: Data? = nil) throws -> String {
        let result = try execute("/usr/bin/git", arguments, input: input)
        if result.status != 0 {
            throw NSError(
                domain: "StackScratchRepository",
                code: Int(result.status),
                userInfo: [NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")): \(result.error)"]
            )
        }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Writes an executable stand-in tool into a directory to put first on `PATH`, and returns that `PATH`.
    func tool(named name: String, script: String) throws -> String {
        let tools = try executable(script, named: name, in: "tools")
        return tools.path + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")
    }

    /// Installs a Git hook in a hooks directory of the repository's own, whatever the global configuration says.
    func hook(named name: String, script: String) throws {
        let hooks = try executable(script, named: name, in: "hooks")
        try git("config", "core.hooksPath", hooks.path)
    }

    private func executable(_ script: String, named name: String, in folder: String) throws -> URL {
        let folder = directory.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        try Data(script.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return folder
    }

    /// Runs the script with `sh` in the repository, or in a directory inside it, with `path` as `PATH` when given.
    func run(_ script: String, path: String? = nil, in subdirectory: String? = nil) throws -> StackProcessResult {
        let file = directory.appendingPathComponent("stack.sh")
        try Data(script.utf8).write(to: file)
        let directory = subdirectory.map { url.appendingPathComponent($0, isDirectory: true) } ?? url
        return try execute("/bin/sh", [file.path], path: path, in: directory)
    }

    func execute(
        _ executable: String,
        _ arguments: [String],
        path: String? = nil,
        in directory: URL? = nil,
        input: Data? = nil
    ) throws -> StackProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory ?? url
        if let path {
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = path
            process.environment = environment
        }
        let output = Pipe()
        let error = Pipe()
        let standardInput = Pipe()
        process.standardOutput = output
        process.standardError = error
        if input != nil {
            process.standardInput = standardInput
        }
        try process.run()
        if let input {
            // The inputs are a few short lines, well inside a pipe's buffer, so writing them first cannot block.
            try standardInput.fileHandleForWriting.write(contentsOf: input)
            try standardInput.fileHandleForWriting.close()
        }
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return StackProcessResult(
            status: process.terminationStatus,
            output: String(bytes: outputData, encoding: .utf8) ?? "",
            error: String(bytes: errorData, encoding: .utf8) ?? ""
        )
    }
}

/// Reports for the revisions the stack script tests commit.
enum StackScenario {
    static let quoted = "Dir With Space/it's.swift"

    static let base: [String: String] = [
        "A.swift": "func callee() {\n    print(1)\n}\n",
        quoted: "func caller() {\n    print(2)\n}\n",
        "Old.swift": "func legacy() {\n}\n",
        "B.swift": "// unchanged body\n"
    ]

    static let target: [String: String] = [
        "A.swift": "func callee(_ value: Int) {\n    print(value)\n}\n",
        quoted: "func caller() {\n    callee(2)\n}\n",
        "Moved/B.swift": "// unchanged body\n",
        "New.swift": "func fresh() {\n}\n"
    ]

    /// The branches a `stack` prefix gives the five slices of `report(base:target:)`.
    static let branches = [
        "stack/1-formatting-and-cosmetic-changes",
        "stack/2-renames-moves-and-rewrites",
        "stack/3-callee",
        "stack/4-caller-s-new-call",
        "stack/5-changes-outside-declarations-in-moved-b-swift"
    ]

    /// Five slices over `base` and `target`: an added function, a removed one, a callee, its caller, and a rename.
    static func report(base: String, target: String) -> RevisionFlowDeltaReport {
        let callee = change(.modified, "callee", path: "A.swift")
        let caller = change(.modified, "caller", path: quoted)
        let legacy = change(.removed, "legacy", path: "Old.swift")
        let fresh = change(.added, "fresh", path: "New.swift")
        let files = [
            delta("A.swift", "A.swift", [callee], base: base, target: target),
            delta(quoted, quoted, [caller], base: base, target: target),
            delta("Old.swift", nil, [legacy], base: base, target: target),
            delta(nil, "New.swift", [fresh], base: base, target: target),
            delta("B.swift", "Moved/B.swift", [], base: base, target: target)
        ]
        let changes = [callee, caller, legacy, fresh]
        return RevisionFlowDeltaReport(
            base: RevisionIdentity(base),
            target: RevisionIdentity(target),
            files: files,
            callGraph: CallGraph(
                nodes: changes.map {
                    CallGraphNode(
                        id: CallGraphNode.stableID(for: $0),
                        name: $0.entityID?.rawValue ?? "",
                        state: .modified
                    )
                },
                edges: [CallGraphEdge(
                    caller: CallGraphNode.stableID(for: caller),
                    callee: CallGraphNode.stableID(for: callee),
                    state: .added
                )]
            ),
            concerns: [
                concern("callee", .behavioral, "`callee`", [callee]),
                concern("caller", .behavioral, "`caller`'s new call", [caller]),
                concern("legacy", .refactoring, "Renames, moves and rewrites", [legacy]),
                concern("fresh", .cosmetic, "Formatting and cosmetic changes", [fresh])
            ]
        )
    }

    /// One behavioral concern per entry of `slices`, each changing one function in each of its paths. A path only in
    /// `baseFiles` is removed and a path only in `targetFiles` is added.
    static func report(
        base: String,
        target: String,
        baseFiles: [String: String],
        targetFiles: [String: String],
        slices: [(title: String, paths: [String])]
    ) -> RevisionFlowDeltaReport {
        var files: [FileFlowDelta] = []
        var concerns: [FlowConcern] = []
        for (index, slice) in slices.enumerated() {
            let changes = slice.paths.map { path in
                let kind: EntityChangeKind = baseFiles[path] == nil ? .added : targetFiles[path] == nil ? .removed :
                    .modified
                let change = change(kind, "f\(files.count)", path: path)
                files.append(delta(
                    baseFiles[path] == nil ? nil : path,
                    targetFiles[path] == nil ? nil : path,
                    [change],
                    base: base,
                    target: target,
                    baseFiles: baseFiles,
                    targetFiles: targetFiles
                ))
                return change
            }
            concerns.append(concern("c\(index)", .behavioral, slice.title, changes))
        }
        return RevisionFlowDeltaReport(
            base: RevisionIdentity(base),
            target: RevisionIdentity(target),
            files: files,
            concerns: concerns
        )
    }

    private static func delta(
        _ old: String?,
        _ new: String?,
        _ changes: [EntityChange],
        base: String,
        target: String,
        baseFiles: [String: String] = StackScenario.base,
        targetFiles: [String: String] = StackScenario.target
    ) -> FileFlowDelta {
        func snapshot(_ path: String, _ text: String?, _ revision: String) -> SourceSnapshot {
            SourceSnapshot(path: path, revision: RevisionIdentity(revision), language: .swift, text: text ?? "")
        }
        return FileFlowDelta(
            comparison: FileComparison(
                old: old.map { snapshot($0, baseFiles[$0], base) },
                new: new.map { snapshot($0, targetFiles[$0], target) }
            ),
            entityChanges: changes,
            functionDeltas: []
        )
    }

    private static func change(_ kind: EntityChangeKind, _ name: String, path: String) -> EntityChange {
        let location = SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
        let end = SourceLocation(utf8Offset: 1, utf16Offset: 1, line: 2, utf16Column: 1)
        let range = SourceRange(start: location, end: end)
        let entity = SourceEntity(
            id: StableID(rawValue: name),
            kind: .function,
            name: name,
            qualifiedName: "\(name)()",
            path: path,
            range: range,
            body: SyntaxNode(id: StableID(rawValue: "body.\(name)"), kind: "block", range: range, text: "")
        )
        return EntityChange(
            kind: kind,
            old: kind == .added ? nil : entity,
            new: kind == .removed ? nil : entity,
            confidence: nil
        )
    }

    private static func concern(
        _ id: String,
        _ kind: FlowConcernKind,
        _ title: String,
        _ members: [EntityChange]
    ) -> FlowConcern {
        FlowConcern(
            id: StableID(rawValue: id),
            kind: kind,
            title: title,
            memberIDs: members.compactMap(\.entityID),
            links: []
        )
    }
}
