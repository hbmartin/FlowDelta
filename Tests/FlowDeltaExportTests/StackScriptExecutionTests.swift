import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

/// Plans a stack for a real two-commit revision and runs the generated script in a temporary repository.
///
/// FlowDeltaGitTests has a shared `TemporaryGitRepository`, but that target does not depend on FlowDeltaExport, so
/// this test keeps a small repository helper of its own.
final class StackScriptExecutionTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlowDeltaStackTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        try git("init", "-q")
        try git("config", "user.name", "FlowDelta Tests")
        try git("config", "user.email", "flowdelta@example.invalid")
        try git("config", "commit.gpgsign", "false")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var repository: URL {
        directory.appendingPathComponent("repository", isDirectory: true)
    }

    private static let quoted = "Dir With Space/it's.swift"

    private static let base: [String: String] = [
        "A.swift": "func callee() {\n    print(1)\n}\n",
        quoted: "func caller() {\n    print(2)\n}\n",
        "Old.swift": "func legacy() {\n}\n",
        "B.swift": "// unchanged body\n"
    ]

    private static let target: [String: String] = [
        "A.swift": "func callee(_ value: Int) {\n    print(value)\n}\n",
        quoted: "func caller() {\n    callee(2)\n}\n",
        "Moved/B.swift": "// unchanged body\n",
        "New.swift": "func fresh() {\n}\n"
    ]

    func testGeneratedGitScriptBuildsTheStackAndRefusesADirtyTree() throws {
        try commit(Self.base, message: "base")
        let baseID = try git("rev-parse", "HEAD")
        try commit(Self.target, message: "target")
        let targetID = try git("rev-parse", "HEAD")
        let plan = FlowStackPlanner.plan(report(base: baseID, target: targetID))
        XCTAssertTrue(plan.isFileAligned)
        let script = try FlowStackScriptRenderer().render(plan)
        let names = FlowStackScriptRenderer().branchNames(for: plan)
        XCTAssertEqual(names, [
            "stack/1-formatting-and-cosmetic-changes",
            "stack/2-renames-moves-and-rewrites",
            "stack/3-callee",
            "stack/4-caller-s-new-call",
            "stack/5-changes-outside-declarations-in-moved-b-swift"
        ])

        try write("dirty\n", to: "A.swift")
        let refused = try run(script)
        XCTAssertEqual(refused.status, 1)
        XCTAssertTrue(refused.error.contains("commit or stash your changes first"), refused.error)
        XCTAssertEqual(try git("branch", "--list", "stack/*"), "")
        try git("checkout", "-q", "--", "A.swift")

        let result = try run(script)
        XCTAssertEqual(result.status, 0, result.error)
        XCTAssertEqual(try git("rev-parse", "\(names[0])^"), baseID)
        for (earlier, later) in zip(names, names.dropFirst()) {
            XCTAssertEqual(try git("rev-parse", "\(later)^"), try git("rev-parse", earlier))
        }
        XCTAssertEqual(try git("rev-parse", "\(names[4])^{tree}"), try git("rev-parse", "\(targetID)^{tree}"))
        XCTAssertEqual(try files(at: names[0]), ["A.swift", "B.swift", Self.quoted, "New.swift", "Old.swift"])
        XCTAssertEqual(try files(at: names[1]), ["A.swift", "B.swift", Self.quoted, "New.swift"])
        XCTAssertEqual(try show(names[2], "A.swift"), Self.target["A.swift"])
        XCTAssertEqual(try show(names[2], Self.quoted), Self.base[Self.quoted])
        XCTAssertEqual(try show(names[3], Self.quoted), Self.target[Self.quoted])
        XCTAssertEqual(try files(at: names[4]), ["A.swift", Self.quoted, "Moved/B.swift", "New.swift"])
        XCTAssertEqual(try git("log", "-1", "--format=%s", names[3]), "`caller`'s new call")
        XCTAssertEqual(try git("rev-parse", "--abbrev-ref", "HEAD"), names[4])
        XCTAssertEqual(try git("remote"), "")
    }

    /// Runs the Graphite flavor with a stand-in `gt` that creates the branch and commits what is staged.
    func testGeneratedGraphiteScriptStacksFromABranchAtTheBase() throws {
        try commit(Self.base, message: "base")
        let baseID = try git("rev-parse", "HEAD")
        try commit(Self.target, message: "target")
        let targetID = try git("rev-parse", "HEAD")
        let plan = FlowStackPlanner.plan(report(base: baseID, target: targetID))
        let options = FlowStackScriptOptions(flavor: .graphite, branchPrefix: "gt")
        let script = try FlowStackScriptRenderer().render(plan, options: options)
        let names = FlowStackScriptRenderer().branchNames(for: plan, prefix: "gt")
        let tools = directory.appendingPathComponent("tools", isDirectory: true)
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let stub = tools.appendingPathComponent("gt")
        try Data("""
        #!/bin/sh
        set -eu
        [ "$1" = create ] && [ "$3" = -m ]
        git checkout -q -b "$2"
        git commit -q -m "$4"

        """.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        let path = tools.path + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")

        let away = try run(script, path: path)
        XCTAssertEqual(away.status, 1)
        XCTAssertTrue(away.error.contains("Graphite stacks on the current branch"), away.error)

        try git("checkout", "-q", "-b", "trunk", baseID)
        let result = try run(script, path: path)
        XCTAssertEqual(result.status, 0, result.error)
        XCTAssertEqual(try git("rev-parse", "\(names[0])^"), baseID)
        for (earlier, later) in zip(names, names.dropFirst()) {
            XCTAssertEqual(try git("rev-parse", "\(later)^"), try git("rev-parse", earlier))
        }
        XCTAssertEqual(try git("rev-parse", "\(names[4])^{tree}"), try git("rev-parse", "\(targetID)^{tree}"))
        XCTAssertEqual(try git("log", "-1", "--format=%s", names[3]), "`caller`'s new call")
    }

    // MARK: Report

    private func report(base: String, target: String) -> RevisionFlowDeltaReport {
        let callee = change(.modified, "callee", path: "A.swift")
        let caller = change(.modified, "caller", path: Self.quoted)
        let legacy = change(.removed, "legacy", path: "Old.swift")
        let fresh = change(.added, "fresh", path: "New.swift")
        func comparison(_ old: String?, _ new: String?) -> FileComparison {
            FileComparison(
                old: old.map { snapshot($0, Self.base[$0], revision: base) },
                new: new.map { snapshot($0, Self.target[$0], revision: target) }
            )
        }
        let files = [
            FileFlowDelta(comparison: comparison("A.swift", "A.swift"), entityChanges: [callee], functionDeltas: []),
            FileFlowDelta(
                comparison: comparison(Self.quoted, Self.quoted),
                entityChanges: [caller],
                functionDeltas: []
            ),
            FileFlowDelta(comparison: comparison("Old.swift", nil), entityChanges: [legacy], functionDeltas: []),
            FileFlowDelta(comparison: comparison(nil, "New.swift"), entityChanges: [fresh], functionDeltas: []),
            FileFlowDelta(comparison: comparison("B.swift", "Moved/B.swift"), entityChanges: [], functionDeltas: [])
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

    private func snapshot(_ path: String, _ text: String?, revision: String) -> SourceSnapshot {
        SourceSnapshot(path: path, revision: RevisionIdentity(revision), language: .swift, text: text ?? "")
    }

    private func change(_ kind: EntityChangeKind, _ name: String, path: String) -> EntityChange {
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

    private func concern(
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

    // MARK: Repository

    private func commit(_ files: [String: String], message: String) throws {
        try git("rm", "-q", "-r", "--ignore-unmatch", ".")
        for (path, text) in files.sorted(by: { $0.key < $1.key }) {
            try write(text, to: path)
        }
        try git("add", "-A")
        try git("commit", "-q", "-m", message)
    }

    private func write(_ text: String, to path: String) throws {
        let file = repository.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func files(at revision: String) throws -> [String] {
        try git("ls-tree", "-r", "--name-only", "-z", revision).split(separator: "\0").map(String.init).sorted()
    }

    private func show(_ revision: String, _ path: String) throws -> String {
        let result = try execute("/usr/bin/git", ["show", "\(revision):\(path)"])
        XCTAssertEqual(result.status, 0, result.error)
        return result.output
    }

    /// Runs git in the repository and returns its trimmed standard output.
    @discardableResult
    private func git(_ arguments: String...) throws -> String {
        let result = try execute("/usr/bin/git", arguments)
        if result.status != 0 {
            throw NSError(
                domain: "StackScriptExecutionTests",
                code: Int(result.status),
                userInfo: [NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")): \(result.error)"]
            )
        }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Runs the script with `sh` in the repository, with `path` as `PATH` when given.
    private func run(_ script: String, path: String? = nil) throws -> (status: Int32, output: String, error: String) {
        let file = directory.appendingPathComponent("stack.sh")
        try Data(script.utf8).write(to: file)
        return try execute("/bin/sh", [file.path], path: path)
    }

    private func execute(
        _ executable: String,
        _ arguments: [String],
        path: String? = nil
    ) throws -> (status: Int32, output: String, error: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = repository
        if let path {
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = path
            process.environment = environment
        }
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            String(bytes: outputData, encoding: .utf8) ?? "",
            String(bytes: errorData, encoding: .utf8) ?? ""
        )
    }
}
