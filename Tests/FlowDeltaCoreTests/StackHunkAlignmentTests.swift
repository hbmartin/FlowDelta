import FlowDeltaCore
import XCTest

final class StackHunkAlignmentTests: XCTestCase {
    private typealias Fixture = StackFixture

    private func id(_ value: String) -> StableID {
        StableID(rawValue: value)
    }

    private func span(_ start: Int, _ count: Int) -> DiffLineSpan {
        DiffLineSpan(start: start, count: count)
    }

    /// The file's diff of `hunks`, under file headers unless `headers` is false.
    private func diff(_ path: String, headers: Bool = true, _ hunks: [String]...) -> String {
        let fileHeaders = headers ? ["diff --git a/\(path) b/\(path)", "--- a/\(path)", "+++ b/\(path)"] : []
        return (fileHeaders + hunks.joined()).joined(separator: "\n") + "\n"
    }

    /// `A.swift` holds `alpha` (lines 0–4, slice one) and `beta` (lines 10–14, slice two); `B.swift` holds `gamma`
    /// (lines 0–9, one) and `delta` (lines 20–29, two); slice two alone changes `C.swift`. Its diffs have file headers
    /// unless `headers` is false.
    private func report(headers: Bool = true) -> RevisionFlowDeltaReport {
        let alpha = Fixture.change(.modified, "alpha", path: "A.swift", lines: 0 ... 4)
        let beta = Fixture.change(.modified, "beta", path: "A.swift", lines: 10 ... 14)
        let gamma = Fixture.change(.modified, "gamma", path: "B.swift", lines: 0 ... 9)
        let delta = Fixture.change(.modified, "delta", path: "B.swift", lines: 20 ... 29)
        let epsilon = Fixture.change(.modified, "epsilon", path: "C.swift", lines: 0 ... 3)
        return Fixture.report(
            [
                Fixture.File("A.swift", [alpha, beta], diff: diff(
                    "A.swift",
                    headers: headers,
                    ["@@ -2 +2 @@", "-x", "+y"],
                    ["@@ -7 +7 @@ between", "-x", "+y"],
                    ["@@ -12,0 +13,2 @@", "+z", "+w"],
                    ["@@ -15 +16,0 @@", "-q"]
                )),
                Fixture.File("B.swift", [gamma, delta], diff: diff("B.swift", headers: headers, ["@@ -5,20 +5,20 @@"])),
                Fixture.File("C.swift", [epsilon], diff: diff("C.swift", headers: headers, ["@@ -1 +1 @@", "-a", "+b"]))
            ],
            concerns: [
                Fixture.concern("one", .behavioral, [alpha, gamma]),
                Fixture.concern("two", .behavioral, [beta, delta, epsilon])
            ]
        )
    }

    func testHunksBelongToTheSlicesWhoseEntitiesTheyTouch() {
        let plan = FlowStackPlanner.plan(report(), alignment: .hunks)

        XCTAssertEqual(plan.slices.map(\.id), Fixture.ids("one", "two"))
        XCTAssertEqual(plan.slices[0].hunks, [
            FlowStackHunk(path: "A.swift", oldLines: span(2, 1), newLines: span(2, 1), sliceIDs: [id("one")])
        ])
        XCTAssertEqual(plan.slices[1].hunks, [
            FlowStackHunk(path: "A.swift", oldLines: span(12, 0), newLines: span(13, 2), sliceIDs: [id("two")]),
            // A deletion is read against the base side.
            FlowStackHunk(path: "A.swift", oldLines: span(15, 1), newLines: span(16, 0), sliceIDs: [id("two")]),
            FlowStackHunk(path: "C.swift", oldLines: span(1, 1), newLines: span(1, 1), sliceIDs: [id("two")])
        ])
        XCTAssertEqual(plan.sharedHunks, [
            // A hunk outside every entity belongs to every slice that changes the file.
            FlowStackHunk(
                path: "A.swift",
                oldLines: span(7, 1),
                newLines: span(7, 1),
                sliceIDs: Fixture.ids("one", "two")
            ),
            FlowStackHunk(
                path: "B.swift",
                oldLines: span(5, 20),
                newLines: span(5, 20),
                sliceIDs: Fixture.ids("one", "two")
            )
        ])
        XCTAssertEqual(plan.sharedFiles.map(\.path), ["A.swift", "B.swift"])
        XCTAssertEqual(plan.slices.map { $0.files.map(\.path) }, [[], ["C.swift"]])
        XCTAssertFalse(plan.isFileAligned)
        XCTAssertEqual(plan.sharedHunks[0].header, "@@ -7,1 +7,1 @@")
    }

    /// File headers are optional: hunks alone align as they do under `diff --git`, `---` and `+++` lines.
    func testHunksWithoutFileHeadersAlignAsWithThem() {
        let bare = FlowStackPlanner.plan(report(headers: false), alignment: .hunks)

        XCTAssertEqual(bare, FlowStackPlanner.plan(report(), alignment: .hunks))
        XCTAssertEqual(bare.diagnostics, [])
        XCTAssertEqual(bare.slices.map(\.hunks.count), [1, 3])
        XCTAssertEqual(bare.sharedHunks.count, 2)
    }

    func testMixedAlignmentSplitsOnlySharedFilesIntoHunks() {
        let hunks = FlowStackPlanner.plan(report(), alignment: .hunks)
        let mixed = FlowStackPlanner.plan(report(), alignment: .mixed)

        XCTAssertEqual(mixed.slices[0].hunks, hunks.slices[0].hunks)
        XCTAssertEqual(mixed.slices[1].hunks.map(\.path), ["A.swift", "A.swift"])
        XCTAssertEqual(mixed.slices[1].files.map(\.path), ["C.swift"])
        XCTAssertEqual(mixed.sharedHunks, hunks.sharedHunks)
        XCTAssertEqual(mixed.sharedFiles, hunks.sharedFiles)
    }

    func testHunkInsideAChangedMemberSkipsItsChangedType() {
        let type = Fixture.change(.modified, "Type", path: "T.swift", lines: 0 ... 30)
        let method = Fixture.change(.modified, "method", path: "T.swift", lines: 5 ... 10)
        let report = Fixture.report(
            [Fixture.File("T.swift", [type, method], diff: diff(
                "T.swift",
                ["@@ -8 +8 @@", "-a", "+b"],
                ["@@ -21 +21 @@", "-a", "+b"],
                ["@@ -10,5 +10,5 @@"]
            ))],
            concerns: [Fixture.concern("type", .behavioral, [type]), Fixture.concern("method", .refactoring, [method])]
        )

        let plan = FlowStackPlanner.plan(report, alignment: .hunks)

        XCTAssertEqual(plan.slices.map(\.id), Fixture.ids("method", "type"))
        XCTAssertEqual(plan.slices.map { $0.hunks.map(\.newLines.start) }, [[8], [21]])
        // Lines 9–13 run past the method's end, into the type's own lines.
        XCTAssertEqual(plan.sharedHunks.map(\.newLines.start), [10])
        XCTAssertEqual(plan.sharedHunks.map(\.sliceIDs), [Fixture.ids("method", "type")])
    }

    func testFilesWithoutAReadableDiffAreOneHunkAndADiagnostic() {
        let alpha = Fixture.change(.modified, "alpha", path: "A.swift", lines: 0 ... 0)
        let beta = Fixture.change(.modified, "beta", path: "A.swift", lines: 1 ... 1)
        let gamma = Fixture.change(.modified, "gamma", path: "B.swift", lines: 0 ... 0)
        let delta = Fixture.change(.modified, "delta", path: "B.swift", lines: 1 ... 1)
        let report = Fixture.report(
            [Fixture.File("A.swift", [alpha, beta]), Fixture.File("B.swift", [gamma, delta], diff: "@@ bogus @@\n")],
            concerns: [
                Fixture.concern("one", .behavioral, [alpha, gamma]),
                Fixture.concern("two", .behavioral, [beta, delta])
            ]
        )

        let plan = FlowStackPlanner.plan(report, alignment: .mixed)

        XCTAssertEqual(plan.diagnostics.map(\.code), [.missingUnifiedDiff, .malformedUnifiedDiff])
        XCTAssertEqual(plan.diagnostics.map(\.path), ["A.swift", "B.swift"])
        // The fixture's base text has one line and its target text two.
        XCTAssertEqual(plan.sharedHunks, ["A.swift", "B.swift"].map {
            FlowStackHunk(path: $0, oldLines: span(1, 1), newLines: span(1, 2), sliceIDs: Fixture.ids("one", "two"))
        })
        XCTAssertTrue(FlowStackPlanner.plan(report, alignment: .files).diagnostics.isEmpty)
    }
}
