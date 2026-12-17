import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class StackPlanRendererTests: XCTestCase {
    func testTextListsSlicesMembersEdgesAndSharedHunkHints() {
        let expected = """
        Stack plan for base..target
        Slices: 3 · Alignment: mixed · File-aligned: no (1 shared file)
        Only source files FlowDelta analyzed are planned; commit other changes, such as non-source files, yourself.

        1. Formatting and cosmetic changes [cosmetic]
           MODIFIED  format()  Q.swift:1
           Files: Q.swift

        2. alpha + beta [behavioral]
           MODIFIED  alpha()  A.swift:1
           ADDED     beta()   B.swift:5
           Files: B.swift (added)
           Hunks:
             A.swift @@ -2,1 +2,1 @@
           Cycle, so its concerns land together: beta() calls alpha(); alpha() calls beta()
           After 1 (required): alpha() calls format()
           After 3 (preferred, not honored): beta() names late()

        3. `late` [behavioral]
           REMOVED  late()  C.swift:10
           Files: C.swift (removed), New/D.swift (from D.swift)
           Hunks:
             A.swift @@ -13,0 +13,2 @@
           After 2 (required): alpha() stops calling late(), which this slice removes

        Shared files — split each between its slices with `git add -p`:
          A.swift (slices 2, 3)
            git add -p -- ':(literal)A.swift'
            @@ -2,1 +2,1 @@  slice 2
            @@ -7,1 +7,1 @@  slices 2, 3
            @@ -13,0 +13,2 @@  slice 3

        Notes:
          The unified diff of `E.swift` does not parse, so its whole change is one hunk.

        """
        XCTAssertEqual(FlowStackPlanRenderer().text(StackPlanFixture.mixedPlan()), expected)
    }

    func testTextForAFileAlignedPlanHasNoSharedSection() {
        let value = FlowStackPlanRenderer().text(StackPlanFixture.alignedPlan(paths: ("it's here.swift", "C.swift")))

        XCTAssertTrue(value.hasPrefix("""
        Stack plan for base..target
        Slices: 2 · Alignment: files · File-aligned: yes
        Only source files FlowDelta analyzed are planned; commit other changes, such as non-source files, yourself.

        1. Formatting and cosmetic changes [cosmetic]
           MODIFIED  format()  it's here.swift:1
           Files: it's here.swift

        """))
        XCTAssertFalse(value.contains("Shared files"))
        XCTAssertFalse(value.contains("Notes:"))
        XCTAssertTrue(value.hasSuffix("Files: C.swift (removed), New/D.swift (from D.swift)\n"))
    }

    func testSharedFileHintsQuotePathsAndEmptyPlansSayThereIsNothingToStack() {
        let plan = FlowStackPlan(
            base: RevisionIdentity("a"),
            target: RevisionIdentity("b"),
            alignment: .files,
            slices: [],
            edges: [],
            sharedFiles: [StackPlanFixture.file("it's.swift", "it's.swift")],
            sharedHunks: [],
            diagnostics: []
        )

        let value = FlowStackPlanRenderer().text(plan)

        XCTAssertTrue(value.contains("No changes to stack."))
        XCTAssertTrue(value.contains("    git add -p -- ':(literal)it'\\''s.swift'\n"))
    }

    /// The instructions for the shared files at two spellings of one path, whose accent is composed two ways, list
    /// each file's own hunks.
    func testSharedFilesAtTwoSpellingsOfAPathListTheirOwnHunks() {
        typealias Fixture = StackPlanFixture
        let decomposed = "\(PathSpellings.decomposed)/a.go"
        let precomposed = "\(PathSpellings.precomposed)/a.go"
        let plan = Fixture.plan(
            [
                Fixture.Slice(name: "one", title: "One", hunks: [Fixture.hunk(decomposed, (2, 1), (2, 1), "one")]),
                Fixture.Slice(name: "two", title: "Two", hunks: [Fixture.hunk(precomposed, (9, 1), (9, 1), "two")])
            ],
            alignment: .mixed,
            sharedFiles: [
                Fixture.file(decomposed, decomposed, "one", "two"),
                Fixture.file(precomposed, precomposed, "one", "two")
            ],
            sharedHunks: [
                Fixture.hunk(decomposed, (5, 1), (5, 1), "one", "two"),
                Fixture.hunk(precomposed, (7, 1), (7, 1), "one", "two")
            ]
        )

        let value = PathSpellings.spelled(FlowStackPlanRenderer().text(plan))

        XCTAssertTrue(value.hasSuffix(#"""
        Shared files — split each between its slices with `git add -p`:
          cafe\u{301}/a.go (slices 1, 2)
            git add -p -- ':(literal)cafe\u{301}/a.go'
            @@ -2,1 +2,1 @@  slice 1
            @@ -5,1 +5,1 @@  slices 1, 2
          caf\u{e9}/a.go (slices 1, 2)
            git add -p -- ':(literal)caf\u{e9}/a.go'
            @@ -7,1 +7,1 @@  slices 1, 2
            @@ -9,1 +9,1 @@  slice 2

        """#), value)
    }

    /// A file renamed to the other spelling of its path, whose accent is composed the other way, reads as renamed.
    func testARenameToTheOtherSpellingOfAPathNamesBothSpellings() {
        let plan = StackPlanFixture.plan([StackPlanFixture.Slice(
            name: "respell",
            title: "Respell",
            files: [StackPlanFixture.file("\(PathSpellings.precomposed).swift", "\(PathSpellings.decomposed).swift")]
        )])

        let value = PathSpellings.spelled(FlowStackPlanRenderer().text(plan))

        XCTAssertTrue(value.contains(#"   Files: cafe\u{301}.swift (from caf\u{e9}.swift)"#), value)
    }

    func testJSONIsSortedAndRoundTrips() throws {
        let plan = StackPlanFixture.mixedPlan()

        let value = try FlowStackPlanRenderer().json(plan)

        XCTAssertTrue(value.hasSuffix("}\n"))
        XCTAssertLessThan(
            try XCTUnwrap(value.range(of: "\"alignment\"")?.lowerBound),
            try XCTUnwrap(value.range(of: "\"base\"")?.lowerBound)
        )
        XCTAssertTrue(value.contains("\"isFileAligned\" : false"))
        XCTAssertEqual(try JSONDecoder().decode(FlowStackPlan.self, from: Data(value.utf8)), plan)
    }
}
