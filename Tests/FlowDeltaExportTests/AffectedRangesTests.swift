import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class AffectedRangesTests: XCTestCase {
    private typealias Fixture = InteropFixture

    func testChangedScopeListsTargetLinesOfAddedAndModifiedNodes() {
        let ranges = AffectedRanges(report: makeReport(), scope: .changed)

        XCTAssertEqual(ranges.scope, .changed)
        XCTAssertEqual(ranges.base, "base")
        XCTAssertEqual(ranges.target, "target")
        XCTAssertEqual(ranges.files, [
            AffectedRanges.File(path: "Sources/A.swift", ranges: [.init(5, 6), .init(11, 11)])
        ])
    }

    func testImpactScopeAddsAffectedNodes() {
        let ranges = AffectedRanges(report: makeReport(), scope: .impact)

        XCTAssertEqual(ranges.files, [
            AffectedRanges.File(path: "Sources/A.swift", ranges: [.init(5, 6), .init(11, 11), .init(13, 13)])
        ])
    }

    func testFunctionsScopeListsWholeChangedFunctionsOnTheTargetSide() {
        let removed = Fixture.change(old: Fixture.entity("gone", path: "Sources/B.swift", lines: 1 ... 9), new: nil)
        let removedFunction = Fixture.function(removed, nodes: [Fixture.node("x", .removed, line: 2)])
        let added = Fixture.change(old: nil, new: Fixture.entity("fresh", path: "Sources/B.swift", lines: 30 ... 32))
        let addedFunction = Fixture.function(added, nodes: [Fixture.node("y", .added, line: 31)])
        let base = makeReport()
        let report = Fixture.report(
            base.entityChanges + [removed, added],
            functions: base.functionDeltas + [removedFunction, addedFunction]
        )

        XCTAssertEqual(AffectedRanges(report: report, scope: .functions).files, [
            AffectedRanges.File(path: "Sources/A.swift", ranges: [.init(3, 20)]),
            AffectedRanges.File(path: "Sources/B.swift", ranges: [.init(31, 33)])
        ])
    }

    func testNoiseThePolicyHidesIsLeftOutOfEveryScope() {
        let change = Fixture.change(
            old: Fixture.entity("tidy", lines: 40 ... 50),
            new: Fixture.entity("tidy", lines: 40 ... 50)
        )
        let function = Fixture.function(change, nodes: [
            Fixture.node("spacing", .modified, line: 42, noise: .formatting),
            Fixture.node("after", .affected, line: 44, triggers: ["spacing"])
        ])
        let report = Fixture.report([change], functions: [function])

        for scope in AffectedRangeScope.allCases {
            XCTAssertEqual(AffectedRanges(report: report, scope: scope, noise: .hideFormatting).files, [], "\(scope)")
            XCTAssertFalse(AffectedRanges(report: report, scope: scope).files.isEmpty, "\(scope)")
        }
    }

    func testRangesAreOneBasedInclusiveSortedAndMerged() {
        let change = Fixture.change(
            old: Fixture.entity("f", lines: 0 ... 30),
            new: Fixture.entity("f", lines: 0 ... 30)
        )
        let spanning = FlowNodeDelta(
            id: StableID(rawValue: "spanning"),
            old: nil,
            new: FlowNode(
                id: StableID(rawValue: "new.spanning"),
                kind: .basicBlock,
                label: "spanning",
                sourceRanges: [
                    // Ends at the start of line 12, so it does not touch it.
                    SourceRange(
                        start: Fixture.location(line: 9, column: 0),
                        end: Fixture.location(line: 12, column: 0)
                    ),
                    Fixture.range(20, 21)
                ],
                sourceOrder: 1
            ),
            state: .added
        )
        let function = Fixture.function(change, nodes: [
            spanning,
            Fixture.node("inside", .modified, line: 10),
            Fixture.node("adjacent", .modified, line: 12),
            Fixture.node("apart", .added, line: 14),
            Fixture.node("overlap", .modified, line: 21)
        ])
        let ranges = AffectedRanges(report: Fixture.report([change], functions: [function]), scope: .changed)

        XCTAssertEqual(ranges.files.map(\.ranges), [[.init(10, 13), .init(15, 15), .init(21, 22)]])
    }

    func testFilesAreSortedByPathAndUnchangedFilesAreLeftOut() {
        func function(_ name: String, _ path: String, _ state: DeltaState) -> (EntityChange, FunctionFlowDelta) {
            let change = Fixture.change(
                old: Fixture.entity(name, path: path, lines: 0 ... 9),
                new: Fixture.entity(name, path: path, lines: 0 ... 9),
                kind: state == .retained ? .unchanged : nil
            )
            return (change, Fixture.function(change, nodes: [Fixture.node("\(name).s", state, line: 3)]))
        }
        let pairs = [
            function("z", "z/Z.swift", .modified),
            function("a", "a/A.swift", .added),
            function("m", "m/M.swift", .retained)
        ]
        let report = Fixture.report(pairs.map(\.0), functions: pairs.map(\.1))

        XCTAssertEqual(AffectedRanges(report: report, scope: .changed).files.map(\.path), ["a/A.swift", "z/Z.swift"])
    }

    /// A changed signature or a removed statement leaves no changed target statement to point at, so the function's
    /// declaration stands for it.
    func testAChangedFunctionWithoutChangedLinesListsItsDeclaration() {
        let change = Fixture.change(
            old: Fixture.entity("signature", lines: 0 ... 9),
            new: Fixture.entity("signature", lines: 20 ... 24)
        )
        let function = Fixture.function(change, nodes: [
            Fixture.node("kept", .retained, line: 21, oldLine: 1),
            Fixture.node("dropped", .removed, line: 5)
        ])
        let report = Fixture.report([change], functions: [function])

        for scope in AffectedRangeScope.allCases {
            XCTAssertEqual(
                AffectedRanges(report: report, scope: scope).files,
                [AffectedRanges.File(path: "Sources/A.swift", ranges: [.init(21, 25)])],
                "\(scope)"
            )
        }
    }

    /// A Swift type whose own code changed around an unchanged method, and an added top-level binding: each lists
    /// the lines no nested declaration covers.
    func testTypeAndBindingChangesListTheirOwnLines() {
        let path = "Sources/Box.swift"
        let type = Fixture.change(
            old: Fixture.entity("Box", path: path, lines: 0 ... 9, kind: .type),
            new: Fixture.entity("Box", path: path, lines: 0 ... 10, kind: .type)
        )
        let method = Fixture.change(
            old: Fixture.entity("size", path: path, lines: 3 ... 5),
            new: Fixture.entity("size", path: path, lines: 4 ... 6),
            kind: .unchanged
        )
        let binding = Fixture.change(
            old: nil,
            new: Fixture.entity("limit", path: path, lines: 12 ... 12, kind: .topLevelBinding)
        )
        let removed = Fixture.change(old: Fixture.entity("Old", path: path, lines: 20 ... 22, kind: .type), new: nil)
        let file = Fixture.file(path, old: "struct Box {}", new: "struct Box { var x = 1 }", changes: [
            type, method, binding, removed
        ])
        let report = RevisionFlowDeltaReport(base: .init("base"), target: .init("target"), files: [file])

        for scope in AffectedRangeScope.allCases {
            XCTAssertEqual(
                AffectedRanges(report: report, scope: scope).files,
                [AffectedRanges.File(path: path, ranges: [.init(1, 4), .init(8, 11), .init(13, 13)])],
                "\(scope)"
            )
        }
    }

    /// Python module-level statements belong to no declaration, so the file changed although no entity did.
    func testAChangedFileWithoutRangesIsListedWhole() {
        let helper = Fixture.entity("helper", path: "pkg/mod.py", lines: 0 ... 1)
        let module = Fixture.file(
            "pkg/mod.py",
            language: .python,
            old: "def helper():\n    pass\nprint(1)\n",
            new: "def helper():\n    pass\nprint(2)\n",
            changes: [Fixture.change(old: helper, new: helper, kind: .unchanged)]
        )
        let sameText = Fixture.file("pkg/same.py", language: .python, old: "x = 1\n", new: "x = 1\n")
        let deleted = Fixture.file("pkg/gone.py", language: .python, old: "x = 1\n", new: nil)
        let report = RevisionFlowDeltaReport(
            base: .init("base"),
            target: .init("target"),
            files: [module, sameText, deleted]
        )

        for scope in AffectedRangeScope.allCases {
            XCTAssertEqual(
                AffectedRanges(report: report, scope: scope).files,
                [AffectedRanges.File(path: "pkg/mod.py", ranges: [.wholeFile])],
                "\(scope)"
            )
        }
    }

    /// With the file's unified diff, changed lines outside every declaration, such as imports and module-level
    /// statements, are listed beside the declarations' own.
    func testDiffLinesOutsideDeclarationsAreListed() {
        let path = "pkg/mod.py"
        let change = Fixture.change(
            old: Fixture.entity("run", path: path, lines: 2 ... 4),
            new: Fixture.entity("run", path: path, lines: 3 ... 5)
        )
        let function = Fixture.function(change, nodes: [Fixture.node("call", .modified, line: 4, oldLine: 3)])
        let diff = """
        diff --git a/pkg/mod.py b/pkg/mod.py
        --- a/pkg/mod.py
        +++ b/pkg/mod.py
        @@ -1,2 +1,3 @@
         import os
        +import sys
         import re
        @@ -4,2 +5,2 @@ def run():
        -    call(1)
        +    call(2)
             return
        @@ -9,3 +10,1 @@
         x = 1
        -y = 2
        -z = 3
        @@ -20,1 +18,0 @@
        -print(x)
        \\ No newline at end of file
        """
        let file = Fixture.file(path, language: .python, old: "a", new: "b", diff: diff, changes: [change], functions: [
            function
        ])
        let report = RevisionFlowDeltaReport(base: .init("base"), target: .init("target"), files: [file])

        XCTAssertEqual(AffectedRanges(report: report, scope: .changed).files, [
            AffectedRanges.File(path: path, ranges: [.init(2, 2), .init(5, 5), .init(10, 10), .init(18, 18)])
        ])
        XCTAssertEqual(AffectedRanges(report: report, scope: .functions).files, [
            AffectedRanges.File(path: path, ranges: [.init(2, 2), .init(4, 6), .init(10, 10), .init(18, 18)])
        ])
    }

    /// The file's lines come from the hunks of its own patch: a diff that also holds another file's patch, as git
    /// prints for a file replaced by a directory of the same name, lends it none of that patch's lines. Lines of
    /// CRLF source end at each line feed.
    func testDiffLinesComeFromTheFilesOwnPatch() {
        let path = "pkg/mod.py"
        let diff = """
        diff --git a/pkg/mod.py b/pkg/mod.py
        --- a/pkg/mod.py
        +++ b/pkg/mod.py
        @@ -2 +2 @@
        -x = 1\r
        +x = 2\r
        @@ -5,0 +6 @@
        +y = 3\r
        diff --git a/pkg/mod.py/child.py b/pkg/mod.py/child.py
        --- a/pkg/mod.py/child.py
        +++ b/pkg/mod.py/child.py
        @@ -30 +30 @@
        -z = 1
        +z = 2

        """
        let file = Fixture.file(path, language: .python, old: "a", new: "b", diff: diff)
        let report = RevisionFlowDeltaReport(base: .init("base"), target: .init("target"), files: [file])

        XCTAssertEqual(AffectedRanges(report: report, scope: .changed).files, [
            AffectedRanges.File(path: path, ranges: [.init(2, 2), .init(6, 6)])
        ])
    }

    func testAdditionalChangedPathsAreListedWholeUnlessTheReportListsThem() {
        let ranges = AffectedRanges(
            report: makeReport(),
            scope: .changed,
            additionalChangedPaths: ["docs/guide.md", "Sources/A.swift", "docs/guide.md", "Package.resolved"]
        )

        XCTAssertEqual(ranges.files, [
            AffectedRanges.File(path: "Package.resolved", ranges: [.wholeFile]),
            AffectedRanges.File(path: "Sources/A.swift", ranges: [.init(5, 6), .init(11, 11)]),
            AffectedRanges.File(path: "docs/guide.md", ranges: [.wholeFile])
        ])
    }

    func testOnlyARevisionWithoutChangedPathsHasNoFiles() {
        let empty = RevisionFlowDeltaReport(base: .init("base"), target: .init("target"), files: [])

        XCTAssertEqual(AffectedRanges(report: empty, scope: .impact).files, [])
        XCTAssertEqual(
            AffectedRanges(report: empty, scope: .impact, additionalChangedPaths: ["README.md"]).files,
            [AffectedRanges.File(path: "README.md", ranges: [.wholeFile])]
        )
    }

    func testAWholeFileRangeCoversTheFileAndCodesAsZeroZero() throws {
        let ranges = AffectedRanges(base: "b", target: "t", scope: .changed, files: [
            AffectedRanges.File(path: "a", ranges: [.init(3, 4)]),
            AffectedRanges.File(path: "a", ranges: [.init(9, 9), .wholeFile])
        ])

        XCTAssertEqual(ranges.files, [AffectedRanges.File(path: "a", ranges: [.wholeFile])])
        XCTAssertEqual(AffectedRanges.LineRange.wholeFile, .init(0, 0))
        XCTAssertTrue(AffectedRanges.LineRange.wholeFile.isWholeFile)
        XCTAssertFalse(AffectedRanges.LineRange(1, 1).isWholeFile)
        let json = try ranges.json()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let files = try XCTUnwrap(object["files"] as? [[String: Any]])
        XCTAssertEqual(files.first?["ranges"] as? [[Int]], [[0, 0]])
        XCTAssertEqual(try JSONDecoder().decode(AffectedRanges.self, from: Data(json.utf8)), ranges)
    }

    func testJSONHasTheDocumentedShapeAndRoundTrips() throws {
        let ranges = AffectedRanges(report: makeReport(), scope: .impact)
        let json = try ranges.json()

        XCTAssertTrue(json.hasSuffix("}\n"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(object.keys.sorted(), ["base", "files", "schemaVersion", "scope", "target"])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertEqual(object["scope"] as? String, "impact")
        let files = try XCTUnwrap(object["files"] as? [[String: Any]])
        XCTAssertEqual(files.first?["path"] as? String, "Sources/A.swift")
        XCTAssertEqual(files.first?["ranges"] as? [[Int]], [[5, 6], [11, 11], [13, 13]])
        XCTAssertEqual(try JSONDecoder().decode(AffectedRanges.self, from: Data(json.utf8)), ranges)
    }

    func testDecodingRejectsMalformedRanges() {
        for ranges in ["[[0, 2]]", "[[-1, 0]]", "[[5, 4]]", "[[1]]", "[[1, 2, 3]]"] {
            let json = """
            {"schemaVersion":1,"base":"b","target":"t","scope":"changed","files":[{"path":"A","ranges":\(ranges)}]}
            """
            XCTAssertThrowsError(try JSONDecoder().decode(AffectedRanges.self, from: Data(json.utf8)), ranges)
        }
    }

    func testMemberwiseInitializerSortsAndMerges() {
        let ranges = AffectedRanges(base: "b", target: "t", scope: .changed, files: [
            AffectedRanges.File(path: "b.swift", ranges: [.init(9, 9), .init(1, 3), .init(2, 5)]),
            AffectedRanges.File(path: "a.swift", ranges: []),
            AffectedRanges.File(path: "b.swift", ranges: [.init(6, 7)])
        ])

        XCTAssertEqual(ranges.files, [AffectedRanges.File(path: "b.swift", ranges: [.init(1, 7), .init(9, 9)])])
    }

    /// The files at two spellings of one path, whose accent is composed two ways, keep their own ranges, and a
    /// changed path the report does not list is listed whole even when the report lists its other spelling.
    func testTheFilesAtTwoSpellingsOfAPathKeepTheirOwnRanges() {
        let decomposed = "\(PathSpellings.decomposed)/a.swift"
        let precomposed = "\(PathSpellings.precomposed)/a.swift"
        func describe(_ ranges: AffectedRanges) -> [String] {
            ranges.files.map { file in
                PathSpellings.spelled(file.path) + " " + file.ranges.map { "\($0.first)-\($0.last)" }
                    .joined(separator: ",")
            }
        }
        let memberwise = AffectedRanges(base: "b", target: "t", scope: .changed, files: [
            AffectedRanges.File(path: precomposed, ranges: [.init(3, 4)]),
            AffectedRanges.File(path: decomposed, ranges: [.init(9, 9)])
        ])
        let report = RevisionFlowDeltaReport(
            base: .init("base"),
            target: .init("target"),
            files: [Fixture.file(precomposed, old: "let a = 1\n", new: "let a = 2\n")]
        )

        let listed = AffectedRanges(report: report, scope: .changed, additionalChangedPaths: [decomposed])

        XCTAssertEqual(describe(memberwise), [#"cafe\u{301}/a.swift 9-9"#, #"caf\u{e9}/a.swift 3-4"#])
        XCTAssertEqual(describe(listed), [#"cafe\u{301}/a.swift 0-0"#, #"caf\u{e9}/a.swift 0-0"#])
    }

    // MARK: Fixture

    /// `compute()` on lines 3–20 (1-based): an added statement on lines 5–6, a modified one on 11, an affected one on
    /// 13, a retained one on 15 and a removed one that was on base line 18.
    private func makeReport() -> RevisionFlowDeltaReport {
        let change = Fixture.change(
            old: Fixture.entity("compute", lines: 2 ... 19),
            new: Fixture.entity("compute", lines: 2 ... 19)
        )
        let added = FlowNodeDelta(
            id: StableID(rawValue: "added"),
            old: nil,
            new: FlowNode(
                id: StableID(rawValue: "new.added"),
                kind: .basicBlock,
                label: "let total = a",
                sourceRanges: [Fixture.range(4, 5)],
                sourceOrder: 4
            ),
            state: .added
        )
        let function = Fixture.function(change, nodes: [
            Fixture.node("entry", .retained, line: nil, kind: .entry),
            added,
            Fixture.node("modified", .modified, line: 10, oldLine: 8),
            Fixture.node("affected", .affected, line: 12, triggers: ["modified"]),
            Fixture.node("retained", .retained, line: 14),
            Fixture.node("removed", .removed, line: 17)
        ])
        return Fixture.report([change], functions: [function])
    }
}
