import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

/// Plans stacks for real revisions and runs the generated scripts in a temporary repository.
final class StackScriptExecutionTests: XCTestCase {
    private var repository: StackScratchRepository!

    override func setUpWithError() throws {
        repository = try StackScratchRepository()
    }

    override func tearDown() {
        repository = nil
    }

    /// Commits the base and target files and returns their commit IDs.
    private func commitRevision(
        base: [String: String] = StackScenario.base,
        target: [String: String] = StackScenario.target
    ) throws -> (base: String, target: String) {
        try (repository.commit(base, message: "base"), repository.commit(target, message: "target"))
    }

    private func script(
        _ report: RevisionFlowDeltaReport,
        _ options: FlowStackScriptOptions = FlowStackScriptOptions()
    ) throws -> String {
        let plan = FlowStackPlanner.plan(report)
        XCTAssertTrue(plan.isFileAligned)
        return try FlowStackScriptRenderer().render(plan, options: options)
    }

    func testGeneratedGitScriptBuildsTheStackAndRefusesADirtyTree() throws {
        let (baseID, targetID) = try commitRevision()
        let plan = FlowStackPlanner.plan(StackScenario.report(base: baseID, target: targetID))
        let script = try FlowStackScriptRenderer().render(plan)
        let names = StackScenario.branches
        XCTAssertEqual(FlowStackScriptRenderer().branchNames(for: plan), names)

        try repository.write("dirty\n", to: "A.swift")
        let refused = try repository.run(script)
        XCTAssertEqual(refused.status, 1)
        XCTAssertTrue(refused.error.contains("commit or stash your changes first"), refused.error)
        XCTAssertEqual(try repository.branches(under: "stack"), [])
        try repository.git("checkout", "-q", "--", "A.swift")

        let result = try repository.run(script)
        XCTAssertEqual(result.status, 0, result.error)
        XCTAssertEqual(result.error, "")
        XCTAssertEqual(try repository.git("rev-parse", "\(names[0])^"), baseID)
        for (earlier, later) in zip(names, names.dropFirst()) {
            XCTAssertEqual(try repository.git("rev-parse", "\(later)^"), try repository.git("rev-parse", earlier))
        }
        XCTAssertEqual(
            try repository.git("rev-parse", "\(names[4])^{tree}"),
            try repository.git("rev-parse", "\(targetID)^{tree}")
        )
        let quoted = StackScenario.quoted
        XCTAssertEqual(try repository.files(at: names[0]), ["A.swift", "B.swift", quoted, "New.swift", "Old.swift"])
        XCTAssertEqual(try repository.files(at: names[1]), ["A.swift", "B.swift", quoted, "New.swift"])
        XCTAssertEqual(try repository.show(names[2], "A.swift"), StackScenario.target["A.swift"])
        XCTAssertEqual(try repository.show(names[2], quoted), StackScenario.base[quoted])
        XCTAssertEqual(try repository.show(names[3], quoted), StackScenario.target[quoted])
        XCTAssertEqual(try repository.files(at: names[4]), ["A.swift", quoted, "Moved/B.swift", "New.swift"])
        XCTAssertEqual(try repository.git("log", "-1", "--format=%s", names[3]), "`caller`'s new call")
        XCTAssertEqual(try repository.git("rev-parse", "--abbrev-ref", "HEAD"), names[4])
        XCTAssertEqual(try repository.git("remote"), "")
    }

    /// Runs the Graphite flavor with a stand-in `gt` that creates the branch and commits what is staged.
    func testGeneratedGraphiteScriptStacksFromABranchAtTheBase() throws {
        let (baseID, targetID) = try commitRevision()
        let options = FlowStackScriptOptions(flavor: .graphite, branchPrefix: "gt")
        let script = try script(StackScenario.report(base: baseID, target: targetID), options)
        let names = StackScenario.branches.map { "gt/" + $0.dropFirst("stack/".count) }
        let path = try repository.tool(named: "gt", script: """
        #!/bin/sh
        set -eu
        [ "$1" = create ] && [ "$3" = -m ]
        git checkout -q -b "$2"
        git commit -q -m "$4"

        """)

        let away = try repository.run(script, path: path)
        XCTAssertEqual(away.status, 1)
        XCTAssertTrue(away.error.contains("Graphite stacks on the current branch"), away.error)

        try repository.git("checkout", "-q", "--detach", baseID)
        let detached = try repository.run(script, path: path)
        XCTAssertEqual(detached.status, 1)
        XCTAssertTrue(detached.error.contains("HEAD is detached"), detached.error)
        XCTAssertTrue(detached.error.contains("gt track"), detached.error)
        XCTAssertEqual(try repository.git("rev-parse", "HEAD"), baseID)
        XCTAssertEqual(try repository.branches(under: "gt"), [])

        try repository.git("checkout", "-q", "-b", "trunk", baseID)
        let result = try repository.run(script, path: path)
        XCTAssertEqual(result.status, 0, result.error)
        XCTAssertEqual(try repository.git("rev-parse", "\(names[0])^"), baseID)
        for (earlier, later) in zip(names, names.dropFirst()) {
            XCTAssertEqual(try repository.git("rev-parse", "\(later)^"), try repository.git("rev-parse", earlier))
        }
        XCTAssertEqual(
            try repository.git("rev-parse", "\(names[4])^{tree}"),
            try repository.git("rev-parse", "\(targetID)^{tree}")
        )
        XCTAssertEqual(try repository.git("log", "-1", "--format=%s", names[3]), "`caller`'s new call")
    }

    func testScriptReadsPathsLiterallyNotAsPathspecPatterns() throws {
        let base = ["[ab].swift": "1\n", "a.swift": "1\n", "b.swift": "1\n", ":c.swift": "1\n"]
        let target = ["[ab].swift": "2\n", "a.swift": "2\n", "b.swift": "2\n", ":c.swift": "2\n"]
        let (baseID, targetID) = try commitRevision(base: base, target: target)
        let report = StackScenario.report(
            base: baseID,
            target: targetID,
            baseFiles: base,
            targetFiles: target,
            slices: [("brackets", ["[ab].swift", ":c.swift"]), ("a", ["a.swift"]), ("b", ["b.swift"])]
        )

        let result = try repository.run(script(report))

        XCTAssertEqual(result.status, 0, result.error)
        XCTAssertEqual(try repository.show("stack/1-brackets", "[ab].swift"), "2\n")
        XCTAssertEqual(try repository.show("stack/1-brackets", ":c.swift"), "2\n")
        XCTAssertEqual(try repository.show("stack/1-brackets", "a.swift"), "1\n")
        XCTAssertEqual(try repository.show("stack/1-brackets", "b.swift"), "1\n")
        XCTAssertEqual(try repository.show("stack/2-a", "a.swift"), "2\n")
        XCTAssertEqual(try repository.show("stack/2-a", "b.swift"), "1\n")
    }

    /// A file renamed to the other spelling of its path, with its accent decomposed where the base precomposed it,
    /// leaves no file at its old spelling: the branch's tree is the target's.
    func testARenameToTheOtherSpellingOfItsPathLeavesOnlyTheNewSpelling() throws {
        let (precomposed, decomposed) = ("Caf\u{e9}.swift", "Cafe\u{301}.swift")
        let text = "func cafe() {\n}\n"
        let baseID = try repository.commitTree([(precomposed, text), ("Other.swift", "1\n")], message: "base")
        let targetID = try repository.commitTree([(decomposed, text), ("Other.swift", "1\n")], message: "target")
        try repository.git("reset", "-q", "--hard", baseID)
        func snapshot(_ path: String, _ revision: String) -> SourceSnapshot {
            SourceSnapshot(path: path, revision: RevisionIdentity(revision), language: .swift, text: text)
        }
        let report = RevisionFlowDeltaReport(
            base: RevisionIdentity(baseID),
            target: RevisionIdentity(targetID),
            files: [FileFlowDelta(
                comparison: FileComparison(old: snapshot(precomposed, baseID), new: snapshot(decomposed, targetID)),
                entityChanges: [],
                functionDeltas: []
            )]
        )

        let result = try repository.run(script(report))

        XCTAssertEqual(result.status, 0, result.error)
        XCTAssertEqual(result.error, "")
        XCTAssertEqual(
            try repository.files(at: "HEAD").map(PathSpellings.spelled),
            [#"Cafe\u{301}.swift"#, "Other.swift"]
        )
        XCTAssertEqual(
            try repository.git("rev-parse", "HEAD^{tree}"),
            try repository.git("rev-parse", "\(targetID)^{tree}")
        )
    }

    func testScriptRefusesUntrackedAndIgnoredFilesItWouldOverwrite() throws {
        let base = ["keep.swift": "1\n"]
        let target = ["keep.swift": "2\n", "a.swift": "theirs\n"]
        let (baseID, targetID) = try commitRevision(base: base, target: target)
        let script = try script(StackScenario.report(
            base: baseID,
            target: targetID,
            baseFiles: base,
            targetFiles: target,
            slices: [("keep", ["keep.swift"]), ("add", ["a.swift"])]
        ))
        try repository.git("checkout", "-q", "-b", "work", baseID)
        try repository.write("mine\n", to: "a.swift")

        let untracked = try repository.run(script)
        XCTAssertEqual(untracked.status, 1)
        XCTAssertTrue(untracked.error.contains("untracked or ignored"), untracked.error)
        XCTAssertTrue(untracked.error.contains("a.swift"), untracked.error)
        XCTAssertFalse(untracked.error.contains("keep.swift"), untracked.error)
        XCTAssertEqual(try repository.read("a.swift"), "mine\n")
        XCTAssertEqual(try repository.branches(under: "stack"), [])

        try repository.write("a.swift\n", to: ".git/info/exclude")
        let ignored = try repository.run(script)
        XCTAssertEqual(ignored.status, 1)
        XCTAssertTrue(ignored.error.contains("a.swift"), ignored.error)
        XCTAssertEqual(try repository.read("a.swift"), "mine\n")
        XCTAssertEqual(try repository.branches(under: "stack"), [])
    }

    func testScriptResolvesSymbolicRevisionsBeforeMovingHead() throws {
        let (baseID, targetID) = try commitRevision()
        let options = FlowStackScriptOptions(baseRevision: "HEAD~1", targetRevision: "HEAD")

        let result = try repository.run(script(StackScenario.report(base: baseID, target: targetID), options))

        XCTAssertEqual(result.status, 0, result.error)
        XCTAssertEqual(try repository.git("rev-parse", "\(StackScenario.branches[0])^"), baseID)
        XCTAssertEqual(
            try repository.git("rev-parse", "\(StackScenario.branches[4])^{tree}"),
            try repository.git("rev-parse", "\(targetID)^{tree}")
        )
    }

    func testScriptRunsFromASubdirectory() throws {
        let (baseID, targetID) = try commitRevision()

        let result = try repository.run(
            script(StackScenario.report(base: baseID, target: targetID)),
            in: "Dir With Space"
        )

        XCTAssertEqual(result.status, 0, result.error)
        XCTAssertEqual(
            try repository.git("rev-parse", "\(StackScenario.branches[4])^{tree}"),
            try repository.git("rev-parse", "\(targetID)^{tree}")
        )
    }

    func testScriptWarnsAboutChangedFilesThatNoSliceHolds() throws {
        let (baseID, targetID) = try commitRevision(
            base: StackScenario.base.merging(["README.md": "old\n"]) { $1 },
            target: StackScenario.target.merging(["README.md": "new\n", "Untouched.md": "same\n"]) { $1 }
        )

        let result = try repository.run(script(StackScenario.report(base: baseID, target: targetID)))

        // Every slice landed, so the stack is usable; the warning names what the top branch still lacks.
        XCTAssertEqual(result.status, 0, result.error)
        XCTAssertTrue(result.error.contains("not part of any slice"), result.error)
        XCTAssertTrue(result.error.contains("README.md\nUntouched.md\n"), result.error)
        XCTAssertEqual(
            try repository.git("diff", "--name-only", targetID, StackScenario.branches[4]),
            "README.md\nUntouched.md"
        )
    }

    func testScriptRefusesBranchesThatAlreadyExist() throws {
        let (baseID, targetID) = try commitRevision()
        try repository.git("branch", StackScenario.branches[1], baseID)
        try repository.git("branch", StackScenario.branches[3], baseID)

        let result = try repository.run(script(StackScenario.report(base: baseID, target: targetID)))

        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.error.contains("already exist"), result.error)
        XCTAssertTrue(result.error.contains(" \(StackScenario.branches[1]) \(StackScenario.branches[3])"), result.error)
        XCTAssertEqual(try repository.branches(under: "stack"), [StackScenario.branches[1], StackScenario.branches[3]])
        XCTAssertEqual(try repository.git("rev-parse", "HEAD"), targetID)
    }

    func testFailedScriptListsItsBranchesAndHowToStartOver() throws {
        let (baseID, targetID) = try commitRevision()
        try repository.git("checkout", "-q", "-b", "it's")
        // The fourth slice's commit fails, after its branch exists.
        try repository.hook(named: "commit-msg", script: "#!/bin/sh\nif grep -q caller \"$1\"; then exit 1; fi\n")

        let result = try repository.run(script(StackScenario.report(base: baseID, target: targetID)))

        XCTAssertNotEqual(result.status, 0)
        let created = StackScenario.branches.prefix(4).joined(separator: " ")
        XCTAssertTrue(result.error.contains("stopped after creating: \(created)."), result.error)
        let advice = try XCTUnwrap(result.error.split(separator: "\n").first { $0.hasPrefix("To start over: ") })
        XCTAssertEqual(
            String(advice),
            "To start over: git reset -q --hard && git checkout -q 'it'\\''s' && git branch -q -D \(created)"
        )
        let cleanup = try repository.execute("/bin/sh", ["-c", String(advice.dropFirst("To start over: ".count))])
        XCTAssertEqual(cleanup.status, 0, cleanup.error)
        XCTAssertEqual(try repository.branches(under: "stack"), [])
        XCTAssertEqual(try repository.git("symbolic-ref", "--short", "HEAD"), "it's")
        XCTAssertEqual(try repository.git("rev-parse", "HEAD"), targetID)
        XCTAssertEqual(try repository.git("status", "--porcelain"), "")
    }

    func testGeneratedScriptsPassShellCheck() throws {
        let directories = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        guard let shellcheck = directories.map({ $0 + "/shellcheck" })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        else { throw XCTSkip("shellcheck is not installed") }
        let report = StackScenario.report(base: "base", target: "target")
        for flavor in FlowStackScriptFlavor.allCases {
            let file = repository.directory.appendingPathComponent("\(flavor).sh")
            try Data(script(report, FlowStackScriptOptions(flavor: flavor)).utf8).write(to: file)
            // SC2016 flags backticks in single quotes, but titles such as '`callee`' are meant to keep them.
            let result = try repository.execute(shellcheck, ["--shell=sh", "--exclude=SC2016", file.path])
            XCTAssertEqual(result.status, 0, "\(flavor): \(result.output)\(result.error)")
        }
    }
}
