@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class StackCommandTests: XCTestCase {
    func testATypeScriptMemberUseThroughAnUnchangedBarrelOrdersTheDefinitionFirst() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write("export { Frame } from './Frame';\n", to: "src/model/index.ts")
        try fixture.write("export class Frame { baseline = 0; }\n", to: "src/model/Frame.ts")
        try fixture.write(
            "import { Frame } from './model';\nexport function draw() { return 0; }\n", to: "src/draw.ts"
        )
        try fixture.commit("base")
        try fixture.write("export class Frame { baseline = 0; width = 20; }\n", to: "src/model/Frame.ts")
        try fixture.write(
            "import { Frame } from './model';\nexport function draw() { return new Frame().width; }\n",
            to: "src/draw.ts"
        )
        try fixture.commit("use width")

        let report = try fixture.report(["HEAD~1"])
        XCTAssertEqual(report.files.map(\.path), ["src/draw.ts", "src/model/Frame.ts"])
        let plan = FlowStackPlanner.plan(report.with(concerns: nil))
        XCTAssertEqual(plan.slices.map { $0.members.map(\.qualifiedName) }, [["Frame"], ["draw()"]])
        XCTAssertEqual(plan.edges.first?.strength, .required)
        XCTAssertEqual(plan.edges.first?.dependencies.first?.reason, .member)
    }

    func testCompactReexportsThroughUnchangedBarrelsPreserveTheExactDependencyOnReplay() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write(#"""
        function matches(text: string) { return /[/*]/.test(text); }
        const marker = `prefix ${"`"}
        ; export*from '../decoy';
        suffix`;
        const label = <div>
        ; export*from '../decoy';
        </div>;
        class Marker {}
        /[/*]/.test('marker');
        debugger
        /[/*]/.test('marker');
        export*from './public';
        """#, to: "src/model/index.tsx")
        try fixture.write("export/* note */{ Frame } from './Frame';\n", to: "src/model/public.ts")
        let original = "export class Frame { baseline = 0; }\n"
        let extended = "export class Frame { baseline = 0; width = 20; render() {} }\n"
        for path in ["src/model/Frame.ts", "src/decoy.ts"] {
            try fixture.write(original, to: path)
        }
        let header = "import { Frame } from './model';\n"
        try fixture.write(header + "export function draw(frame: Frame) { return 0; }\n", to: "src/draw.ts")
        try fixture.commit("base")
        for path in ["src/model/Frame.ts", "src/decoy.ts"] {
            try fixture.write(extended, to: path)
        }
        try fixture.write(
            header + "export function draw(frame: Frame) { frame.render(); return frame.width; }\n", to: "src/draw.ts"
        )
        try fixture.commit("draw the imported Frame")

        let report = try fixture.report(["HEAD~1"])
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let edge = try XCTUnwrap(graph.edges.first { nodes[$0.callee]?.name == "Frame.render()" })
        XCTAssertEqual(nodes[edge.callee]?.path, "src/model/Frame.ts")
        XCTAssertEqual(edge.resolution, .receiver)
        let frameChanges = report.entityChanges.filter { $0.new?.path == "src/model/Frame.ts" }
        let definition = try XCTUnwrap(frameChanges.first { $0.new?.name == "Frame" }?.entityID)
        let renderer = try XCTUnwrap(frameChanges.first { $0.new?.name == "render" }?.entityID)
        let draw = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "draw" }?.entityID)
        let plan = FlowStackPlanner.plan(report.with(concerns: nil))
        let memberDependencies = plan.edges.flatMap(\.dependencies).filter {
            $0.reason == .member && $0.dependent == draw
        }
        XCTAssertEqual(Set(memberDependencies.map(\.prerequisite)), [definition, renderer])

        let saved = try fixture.saveReport(["HEAD~1"], as: "report.json")
        let fresh = fixture.run(["stack", "--format", "json", "HEAD~1"])
        let replay = try runWithoutGit(["stack", "--format", "json", "--report", saved], in: temporaryDirectory())
        XCTAssertEqual(fresh.status, 0, fresh.error)
        XCTAssertEqual(replay.status, 0, replay.error)
        XCTAssertEqual(replay.output, fresh.output)
    }

    func testThePlanIsWrittenInEveryFormat() throws {
        let fixture = try sharedFileFixture()
        let report = try fixture.report(["HEAD~1"])
        let plan = FlowStackPlanner.plan(report, alignment: .mixed)
        XCTAssertEqual(plan.slices.count, 2)
        XCTAssertFalse(plan.isFileAligned)

        let text = fixture.run(["stack", "HEAD~1"])
        XCTAssertEqual(text.status, 0, text.error)
        XCTAssertEqual(text.output, FlowStackPlanRenderer().text(plan))
        XCTAssertEqual(text.error, "")

        let markdown = fixture.run(["stack", "--format", "markdown", "HEAD~1"])
        XCTAssertEqual(markdown.status, 0, markdown.error)
        XCTAssertEqual(markdown.output, "## Stack plan\n\n```text\n" + FlowStackPlanRenderer().text(plan) + "```\n")

        let json = fixture.run(["stack", "--format", "json", "--alignment", "files", "HEAD~1"])
        XCTAssertEqual(json.status, 0, json.error)
        XCTAssertEqual(try decode(FlowStackPlan.self, from: json.output), FlowStackPlanner.plan(report))
    }

    func testMergeAndMoveEditTheConcernsBeforePlanning() throws {
        let fixture = try sharedFileFixture()
        let report = try fixture.report(["HEAD~1"])
        let unedited = FlowStackPlanner.plan(report, alignment: .mixed)

        var merged = FlowConcernEditing(report: report)
        try merged.merge(unedited.slices.flatMap(\.concernIDs))
        let expectedMerge = FlowStackPlanner.plan(merged.report, alignment: .mixed)
        XCTAssertEqual(expectedMerge.slices.count, 1)
        for value in ["1,2", unedited.slices.flatMap(\.concernIDs).map(\.rawValue).joined(separator: ",")] {
            let result = fixture.run(["stack", "--merge", value, "--format", "json", "HEAD~1"])
            XCTAssertEqual(result.status, 0, result.error)
            XCTAssertEqual(try decode(FlowStackPlan.self, from: result.output), expectedMerge, value)
        }

        let second = try XCTUnwrap(unedited.slices[0].members.first { $0.qualifiedName == "second()" })
        var moved = FlowConcernEditing(report: report)
        try moved.move(member: second.id, to: unedited.slices[1].concernIDs[0])
        let expectedMove = FlowStackPlanner.plan(moved.report, alignment: .mixed)
        XCTAssertTrue(expectedMove.isFileAligned)
        let target = unedited.slices[1].concernIDs[0].rawValue
        XCTAssertTrue(target.hasPrefix("concern:"), target)
        for value in [
            "second:2",
            "second():2",
            "\(second.id.rawValue):2",
            "second:\(target)",
            "\(second.id.rawValue):\(target)"
        ] {
            let result = fixture.run(["stack", "--move", value, "--format", "json", "HEAD~1"])
            XCTAssertEqual(result.status, 0, result.error)
            XCTAssertEqual(try decode(FlowStackPlan.self, from: result.output), expectedMove, value)
        }
    }

    func testMovesToASliceUseItsOriginalNumberAfterEarlierMovesEmptiedItsFirstConcern() throws {
        let fixture = try cycleFixture()
        let report = try fixture.report(["HEAD~1"])
        let unedited = FlowStackPlanner.plan(report, alignment: .mixed)
        XCTAssertEqual(unedited.slices.map(\.concernIDs.count), [2, 1])
        let members = unedited.slices.flatMap(\.members)
        let ping = try XCTUnwrap(members.first { $0.qualifiedName.hasPrefix("ping") }).id
        let solo = try XCTUnwrap(members.first { $0.qualifiedName.hasPrefix("solo") }).id
        XCTAssertEqual(unedited.slices[0].members.first?.id, ping)
        let pongConcern = unedited.slices[0].concernIDs[1]

        // Moving ping out empties slice 1's first concern; slice 1 still holds pong's.
        var editing = FlowConcernEditing(report: report)
        try editing.move(member: ping, to: unedited.slices[1].concernIDs[0])
        try editing.move(member: solo, to: pongConcern)
        let twoMoves = FlowStackPlanner.plan(editing.report, alignment: .mixed)
        try editing.move(member: ping, to: XCTUnwrap(editing.currentID(of: pongConcern)))
        let threeMoves = FlowStackPlanner.plan(editing.report, alignment: .mixed)
        for (moves, expected) in [(["ping:2", "solo:1"], twoMoves), (["ping:2", "solo:1", "ping:1"], threeMoves)] {
            let result = fixture.run(["stack"] + moves.flatMap { ["--move", $0] } + ["--format", "json", "HEAD~1"])
            XCTAssertEqual(result.status, 0, "\(moves): \(result.error)")
            XCTAssertEqual(try decode(FlowStackPlan.self, from: result.output), expected, "\(moves)")
        }

        let emptied = fixture.run(["stack", "--move", "solo:1", "--move", "ping:2", "HEAD~1"])
        XCTAssertEqual(emptied.status, 1)
        XCTAssertEqual(emptied.error, "Error: Earlier moves left slice 2 without changes, so it cannot take ping.\n")
    }

    func testSlicesAndNamesThatMatchNothingAreErrors() throws {
        let fixture = try sharedFileFixture()
        for (arguments, message) in [
            (["--merge", "1,3"], "There is no slice 3: the plan has 2 slices."),
            (["--merge", "unknown,1"], "No concern has the ID unknown."),
            (["--move", "nothing:1"], "No changed entity is named nothing."),
            (["--move", "second:7"], "There is no slice 7: the plan has 2 slices.")
        ] {
            let result = fixture.run(["stack"] + arguments + ["HEAD~1"])
            XCTAssertEqual(result.status, 1, "\(arguments)")
            XCTAssertEqual(result.error, "Error: \(message)\n", "\(arguments)")
            XCTAssertEqual(result.output, "", "\(arguments)")
        }
    }

    func testTheScriptIsWrittenButNeverRunAndRefusesADirtyTree() throws {
        let fixture = try sharedFileFixture()
        let head = try fixture.objectID("HEAD")
        let branches = try fixture.git("branch", "--list")

        let shared = fixture.run(["stack", "--script", "git", "HEAD~1"])
        XCTAssertEqual(shared.status, 1)
        XCTAssertTrue(shared.error.hasPrefix(
            "Error: The plan is not file-aligned: more than one slice changes Shared.swift."
        ), shared.error)
        XCTAssertTrue(shared.error.contains("--merge n,m"), shared.error)

        let graphite = fixture.run([
            "stack",
            "--move",
            "second:2",
            "--script",
            "graphite",
            "--branch-prefix",
            "review",
            "HEAD~1"
        ])
        XCTAssertEqual(graphite.status, 0, graphite.error)
        XCTAssertTrue(graphite.output.hasPrefix("#!/bin/sh\n"), graphite.output)
        XCTAssertTrue(graphite.output.contains("gt create 'review/1-label'"), graphite.output)

        let written = fixture.run(["stack", "--move", "second:2", "--script", "git", "-o", "stack.sh", "HEAD~1"])
        XCTAssertEqual(written.status, 0, written.error)
        XCTAssertEqual(written.output, "")
        let script = try String(contentsOf: fixture.directory.appending(path: "stack.sh"), encoding: .utf8)
        XCTAssertTrue(script.hasPrefix("#!/bin/sh\n"), script)
        XCTAssertFalse(script.contains("git push"), script)
        XCTAssertEqual(try fixture.objectID("HEAD"), head)
        XCTAssertEqual(try fixture.git("branch", "--list"), branches)

        try fixture.write("func label() -> String {\n    return \"dirty\"\n}\n", to: "Labels.swift")
        let dirty = try runScript(in: fixture)
        XCTAssertNotEqual(dirty.status, 0)
        XCTAssertTrue(dirty.error.contains("commit or stash your changes first"), dirty.error)
        XCTAssertEqual(try fixture.git("branch", "--list"), branches)

        try fixture.git("checkout", "-q", "--", "Labels.swift")
        let clean = try runScript(in: fixture)
        XCTAssertEqual(clean.status, 0, clean.error)
        XCTAssertEqual(
            try fixture.git("branch", "--list", "stack/*", "--format=%(refname:short)"),
            "stack/1-label\nstack/2-double-and-2-related-changes\n"
        )
        XCTAssertEqual(try fixture.git("diff", "--stat", head, "stack/2-double-and-2-related-changes"), "")
    }

    func testANameThatMatchesNothingAfterAFailedAnalysisReportsTheFailureFirst() throws {
        let fixture = try sharedFileFixture()
        try fixture.write(unanalyzableSwiftFile, to: "Big.swift")
        try fixture.commit("big")

        let result = fixture.run(["stack", "--move", "big:1", "HEAD~2"])
        XCTAssertEqual(result.status, 1)
        XCTAssertEqual(result.error, """
        Analysis failed in Big.swift: Could not analyze Big.swift: nodeLimitExceeded(limit: 100000).
        Error: No changed entity is named big.

        """)
        XCTAssertEqual(result.output, "")
    }

    func testWorkingStateTargetsAndBadPrefixesCannotBeScripted() throws {
        let fixture = try sharedFileFixture()
        let worktree = fixture.run(["stack", "--merge", "1,2", "--script", "git", "--worktree", "HEAD~1"])
        XCTAssertEqual(worktree.status, 1)
        XCTAssertEqual(worktree.error, """
        Error: WORKTREE is not a commit that Git can check files out of. Commit the changes first, then plan the \
        stack against that commit.

        """)

        let prefix = fixture.run(["stack", "--merge", "1,2", "--script", "git", "--branch-prefix", "a..b", "HEAD~1"])
        XCTAssertEqual(prefix.status, 64)
        XCTAssertTrue(
            prefix.error.hasPrefix("Error: --branch-prefix a..b does not make valid Git branch names."),
            prefix.error
        )
    }

    func testReportReadsASavedAnalysisWithoutGit() throws {
        let fixture = try sharedFileFixture()
        let saved = try fixture.saveReport(["HEAD~1"], as: "report.json")
        let direct = fixture.run(["stack", "--move", "second:2", "--script", "git", "HEAD~1"])
        XCTAssertEqual(direct.status, 0, direct.error)
        let replay = try runWithoutGit(
            ["stack", "--move", "second:2", "--script", "git", "--report", saved],
            in: temporaryDirectory()
        )
        XCTAssertEqual(replay.status, 0, replay.error)
        XCTAssertEqual(replay.output, direct.output)
    }

    func testUsageErrorsExitWith64() throws {
        let directory = try temporaryDirectory()
        for arguments in [
            ["stack"],
            ["stack", "--branch-prefix", "review", "HEAD~1"],
            ["stack", "--script", "git", "--format", "json", "HEAD~1"],
            ["stack", "--script", "svn", "HEAD~1"],
            ["stack", "--merge", "1", "HEAD~1"],
            ["stack", "--merge", "1,,2", "HEAD~1"],
            ["stack", "--merge", "0,1", "HEAD~1"],
            ["stack", "--move", "second", "HEAD~1"],
            ["stack", "--move", ":1", "HEAD~1"],
            ["stack", "--move", "second:", "HEAD~1"],
            ["stack", "--move", "second:two", "HEAD~1"],
            ["stack", "--move", "second:concern:", "HEAD~1"],
            ["stack", "--script", "git", "--branch-prefix", "a..b", "HEAD~1"],
            ["stack", "--script", "git", "--branch-prefix", "", "HEAD~1"],
            ["stack", "--alignment", "lines", "HEAD~1"],
            ["stack", "--report", "report.json", "HEAD~1"]
        ] {
            let result = runWithoutGit(arguments, in: directory)
            XCTAssertEqual(result.status, 64, "\(arguments): \(result.error)")
            XCTAssertEqual(result.output, "", "\(arguments)")
        }
    }

    /// A repository whose last commit changes `ping(_:)`'s body and parameter name, moves `pong(_:)` unchanged from
    /// Ping.swift to Pong.swift, and changes `solo()`. Ping and pong call each other, and the planner's conservative
    /// rule requires both calls: ping's header changes and pong moves, although Swift would build either way. So the
    /// plan's first slice holds both ping's behavioral concern and pong's refactoring concern, in that order; its
    /// second slice holds solo.
    private func cycleFixture() throws -> GitFixture {
        let fixture = try temporaryGitFixture()
        let pong = "func pong(_ n: Int) -> Int {\n    if n <= 0 { return 1 }\n    return ping(n - 1)\n}\n"
        let ping = { (comparison: String, name: String) in
            "func ping(_ \(name): Int) -> Int {\n    if \(name) \(comparison) 0 { return 0 }\n    return pong(\(name) - 1)\n}\n"
        }
        try fixture.write(ping("<=", "n") + "\n" + pong, to: "Ping.swift")
        try fixture.write("func solo() -> Int {\n    return 1\n}\n", to: "Solo.swift")
        try fixture.commit("base")
        try fixture.write(ping("<", "m"), to: "Ping.swift")
        try fixture.write(pong, to: "Pong.swift")
        try fixture.write("func solo() -> Int {\n    return 2\n}\n", to: "Solo.swift")
        try fixture.commit("target")
        return fixture
    }

    /// A repository whose last commit changes `double(_:)` in Math.swift, `label()` in Labels.swift, and in
    /// Shared.swift `first()` to call `double(_:)` and `second()` to call `label()`. Its plan has two slices that
    /// share Shared.swift.
    private func sharedFileFixture() throws -> GitFixture {
        let fixture = try temporaryGitFixture()
        try fixture.write("func double(_ x: Int) -> Int {\n    return x * 2\n}\n", to: "Math.swift")
        try fixture.write("func label() -> String {\n    return \"a\"\n}\n", to: "Labels.swift")
        try fixture.write(
            "func first() -> Int {\n    return 1\n}\n\nfunc second() -> Int {\n    return 2\n}\n",
            to: "Shared.swift"
        )
        try fixture.commit("base")
        try fixture.write("func double(_ x: Int) -> Int {\n    return x * 3\n}\n", to: "Math.swift")
        try fixture.write("func label() -> String {\n    return \"b\"\n}\n", to: "Labels.swift")
        try fixture.write(
            "func first() -> Int {\n    return double(1)\n}\n\nfunc second() -> Int {\n    return label().count\n}\n",
            to: "Shared.swift"
        )
        try fixture.commit("target")
        return fixture
    }

    /// Runs the fixture's `stack.sh` with `/bin/sh`, as a person would, with a Git identity to commit with.
    private func runScript(in fixture: GitFixture) throws -> CommandResult {
        let process = Process()
        let output = Pipe()
        let error = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["stack.sh"]
        process.currentDirectoryURL = fixture.directory
        var environment = fixture.environment
        for name in ["GIT_AUTHOR", "GIT_COMMITTER"] {
            environment["\(name)_NAME"] = "FlowDelta"
            environment["\(name)_EMAIL"] = "test@example.com"
        }
        process.environment = environment
        process.standardOutput = output
        process.standardError = error
        try process.run()
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CommandResult(
            status: process.terminationStatus,
            output: String(bytes: outputData, encoding: .utf8) ?? "",
            error: String(bytes: errorData, encoding: .utf8) ?? ""
        )
    }
}
