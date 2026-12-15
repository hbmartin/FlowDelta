import FlowDeltaCore
import Foundation
import XCTest

/// A source gutter's marks come from the file's `-U0` hunks, the node states of its functions mapped through their
/// source ranges, and coverage. Lines are 1-based in diffs and fixtures and 0-based in marks.
final class FlowSourceMarksTests: XCTestCase {
    private typealias Mark = FlowSourceMark

    // MARK: Hunks

    func testHunksMarkAddedModifiedAndRemovedTargetLines() throws {
        let diff = """
        diff --git a/Sources/Cart.swift b/Sources/Cart.swift
        --- a/Sources/Cart.swift
        +++ b/Sources/Cart.swift
        @@ -1,0 +2 @@ func shippingTotal(items: [Item]) -> Int {
        +    guard !items.isEmpty else { return 0 }
        @@ -4 +5 @@
        -        if item.taxable {
        +        if item.isTaxable {
        @@ -9 +9,0 @@
        -    print(fee)
        """
        let marks = try XCTUnwrap(FlowSourceMarks(file: file(diff: diff, functions: []), side: .target))

        XCTAssertEqual(marks.path, ExplainFixture.path)
        XCTAssertEqual(marks.side, .target)
        XCTAssertEqual(marks.lineCount, 11)
        XCTAssertEqual(marks.marks, [
            Mark(kind: .added, line: 1),
            Mark(kind: .modified, line: 4),
            Mark(kind: .removed, line: 9, isBetweenLines: true)
        ])
    }

    func testHunksMarkTheBaseSideTheOtherWayAround() throws {
        let diff = """
        @@ -1,0 +2 @@
        +    guard !items.isEmpty else { return 0 }
        @@ -4 +5 @@
        -        if item.taxable {
        +        if item.isTaxable {
        @@ -9 +9,0 @@
        -    print(fee)
        """
        let marks = try XCTUnwrap(FlowSourceMarks(file: file(diff: diff, functions: []), side: .base))

        XCTAssertEqual(marks.lineCount, 16)
        XCTAssertEqual(marks.marks, [
            Mark(kind: .added, line: 1, isBetweenLines: true),
            Mark(kind: .modified, line: 3),
            Mark(kind: .removed, line: 8)
        ])
    }

    func testAPureDeletionSitsBetweenLinesAtEitherEndOfTheFile() throws {
        let diff = """
        @@ -1,2 +0,0 @@
        -import Foundation
        -
        @@ -14,3 +11,0 @@
        -// one
        -// two
        -// three
        """
        for ending in ["", "\n"] {
            let file = file(diff: diff, functions: [], ending: ending)
            let marks = try XCTUnwrap(FlowSourceMarks(file: file, side: .target))

            XCTAssertEqual(marks.lineCount, 11, ending.debugDescription)
            XCTAssertEqual(marks.marks, [
                Mark(kind: .removed, line: 0, isBetweenLines: true),
                Mark(kind: .removed, line: 11, isBetweenLines: true)
            ])
            XCTAssertEqual(marks.marks.last?.line, marks.lineCount, "The last deletion follows the last line")
            XCTAssertEqual(marks.accessibilityText(forLine: 11), "End of file: lines removed", ending.debugDescription)
        }
    }

    func testLinesEndAtANewlineRatherThanStartingAnother() throws {
        for (text, count) in [("", 0), ("a", 1), ("a\n", 1), ("a\nb", 2), ("a\nb\n", 2), ("\n", 1), ("a\n\n", 2)] {
            let file = textFile(old: text, new: text, diff: nil)
            let marks = try XCTUnwrap(FlowSourceMarks(file: file, side: .target))
            XCTAssertEqual(marks.lineCount, count, text.debugDescription)
        }
    }

    func testChangesAfterTheLastLineReadAsTheEndOfTheFileWithOrWithoutAFinalNewline() throws {
        for ending in ["\n", ""] {
            let removal = textFile(old: "a\nb\nc" + ending, new: "a\nb" + ending, diff: "@@ -3 +2,0 @@\n-c")
            let target = try XCTUnwrap(FlowSourceMarks(file: removal, side: .target))
            XCTAssertEqual(target.lineCount, 2)
            XCTAssertEqual(target.marks, [Mark(kind: .removed, line: 2, isBetweenLines: true)])
            XCTAssertEqual(target.accessibilityText(forLine: 2), "End of file: lines removed", ending.debugDescription)
            let base = try XCTUnwrap(FlowSourceMarks(file: removal, side: .base))
            XCTAssertEqual(base.lineCount, 3)
            XCTAssertEqual(base.marks, [Mark(kind: .removed, line: 2)])
            XCTAssertEqual(base.accessibilityText(forLine: 2), "Line 3: removed")

            let addition = textFile(old: "a\nb" + ending, new: "a\nb\nc" + ending, diff: "@@ -2,0 +3 @@\n+c")
            let before = try XCTUnwrap(FlowSourceMarks(file: addition, side: .base))
            XCTAssertEqual(before.marks, [Mark(kind: .added, line: 2, isBetweenLines: true)])
            XCTAssertEqual(before.accessibilityText(forLine: 2), "End of file: lines added", ending.debugDescription)
        }
    }

    func testHunksAtTheEndOfTheFileStayWithinTheText() throws {
        let diff = """
        @@ -15,0 +10,2 @@
        +let a = 1
        +let b = 2
        @@ -16 +12,3 @@
        -stale
        +past
        +the
        +end
        @@ -16,0 +40,0 @@
        @@ -16 +40,2 @@
        -gone
        +far
        +away
        """
        let marks = try XCTUnwrap(FlowSourceMarks(file: file(diff: diff, functions: []), side: .target))

        XCTAssertEqual(marks.marks, [Mark(kind: .added, line: 9), Mark(kind: .added, line: 10)])
    }

    func testAMalformedOrMissingDiffAddsNoHunkMarks() throws {
        for diff in [nil, "@@ reference @@"] {
            let marks = try XCTUnwrap(FlowSourceMarks(file: file(diff: diff, functions: []), side: .target))
            XCTAssertEqual(marks.marks, [], String(describing: diff))
        }
    }

    /// File headers are optional: hunks alone mark both sides as they do under `diff --git`, `index`, `---` and
    /// `+++` lines.
    func testHunksWithoutFileHeadersMarkTheSameLines() throws {
        let hunks = """
        @@ -1,0 +2 @@ func shippingTotal(items: [Item]) -> Int {
        +    guard !items.isEmpty else { return 0 }
        @@ -4 +5 @@
        -        if item.taxable {
        +        if item.isTaxable {
        @@ -9 +9,0 @@
        -    print(fee)
        """
        let path = ExplainFixture.path
        let headers = "diff --git a/\(path) b/\(path)\nindex 1111111..2222222 100644\n--- a/\(path)\n+++ b/\(path)\n"
        for side in [FlowExplainSide.base, .target] {
            let headed = try XCTUnwrap(FlowSourceMarks(file: file(diff: headers + hunks, functions: []), side: side))
            let bare = try XCTUnwrap(FlowSourceMarks(file: file(diff: hunks, functions: []), side: side))
            XCTAssertEqual(bare, headed, "\(side)")
            XCTAssertEqual(bare.marks.count, 3, "\(side)")
        }
    }

    // MARK: Node states

    func testNodeStatesMarkTheirLinesOnEachSide() throws {
        let file = file(diff: nil, functions: [ExplainFixture.shippingTotal])

        let target = try XCTUnwrap(FlowSourceMarks(file: file, side: .target))
        XCTAssertEqual(target.marks, [
            Mark(kind: .added, line: 1),
            Mark(kind: .modified, line: 4),
            Mark(kind: .affected, line: 5),
            Mark(kind: .affected, line: 8),
            Mark(kind: .affected, line: 9)
        ])

        let base = try XCTUnwrap(FlowSourceMarks(file: file, side: .base))
        XCTAssertEqual(base.marks, [
            Mark(kind: .modified, line: 3),
            Mark(kind: .affected, line: 4),
            Mark(kind: .affected, line: 7),
            Mark(kind: .removed, line: 8),
            Mark(kind: .affected, line: 9)
        ])
    }

    func testHunkKindsWinOverNodeStatesOnTheSameLine() throws {
        let diff = """
        @@ -5 +6 @@
        -        total += item.tax
        +        total += item.tax * 2
        """
        let marks = try XCTUnwrap(FlowSourceMarks(
            file: file(diff: diff, functions: [ExplainFixture.shippingTotal]),
            side: .target
        ))

        XCTAssertEqual(marks.marks(onLine: 5), [Mark(kind: .modified, line: 5)])
        XCTAssertEqual(marks.marks(onLine: 8), [Mark(kind: .affected, line: 8)])
    }

    func testANodeLeavesTheLinesOfStatementsNestedInItToThem() throws {
        let function = ExplainFixture.function(nodes: [
            .init(name: "loop", state: .affected, kind: .condition, label: "for item in items", lines: 4 ... 8),
            .init(name: "body", state: .modified, label: "total += item.tax", lines: 6 ... 6, startColumn: 8)
        ])
        let marks = try XCTUnwrap(FlowSourceMarks(file: file(diff: nil, functions: [function]), side: .target))

        XCTAssertEqual(marks.marks, [
            Mark(kind: .affected, line: 3),
            Mark(kind: .affected, line: 4),
            Mark(kind: .modified, line: 5),
            Mark(kind: .affected, line: 6),
            Mark(kind: .affected, line: 7)
        ])
    }

    func testNodesSharingALineCombineIntoOneChange() throws {
        let function = ExplainFixture.function(nodes: [
            .init(name: "a", state: .added, label: "a()", lines: 3 ... 3, endColumn: 10),
            .init(name: "b", state: .affected, label: "b()", lines: 3 ... 3, startColumn: 12),
            .init(name: "c", state: .added, label: "c()", lines: 4 ... 4, endColumn: 10),
            .init(name: "d", state: .modified, label: "d()", lines: 4 ... 4, startColumn: 12)
        ])
        let marks = try XCTUnwrap(FlowSourceMarks(file: file(diff: nil, functions: [function]), side: .target))

        XCTAssertEqual(marks.marks, [Mark(kind: .added, line: 2), Mark(kind: .modified, line: 3)])
    }

    func testTheNoisePolicyDropsHiddenChangesAndWhatTheyAffected() throws {
        let file = file(diff: nil, functions: [ExplainFixture.shippingTotal(conditionNoise: .formatting)])

        let shown = try XCTUnwrap(FlowSourceMarks(file: file, side: .target))
        XCTAssertEqual(shown.marks(onLine: 4), [Mark(kind: .modified, line: 4)])
        XCTAssertEqual(shown.marks(onLine: 5), [Mark(kind: .affected, line: 5)])

        let hidden = try XCTUnwrap(FlowSourceMarks(file: file, side: .target, noise: .hideFormatting))
        XCTAssertEqual(hidden.marks(onLine: 4), [])
        XCTAssertEqual(hidden.marks(onLine: 5), [], "Nothing is left to affect the loop body")
        XCTAssertEqual(hidden.marks(onLine: 1), [Mark(kind: .added, line: 1)])
    }

    func testFunctionsDeclaredInAnotherFileMarkNothing() throws {
        let moved = ExplainFixture.function(
            path: "Sources/Other.swift",
            nodes: [.init(name: "x", state: .modified, label: "x()", lines: 3 ... 3)]
        )
        let marks = try XCTUnwrap(FlowSourceMarks(file: file(diff: nil, functions: [moved]), side: .target))

        XCTAssertEqual(marks.marks, [])
    }

    func testASideTheFileDoesNotHaveHasNoMarks() {
        let added = FileFlowDelta(
            comparison: FileComparison(old: nil, new: snapshot("head", ExplainFixture.newText)),
            entityChanges: [],
            functionDeltas: []
        )

        XCTAssertNil(FlowSourceMarks(file: added, side: .base))
        XCTAssertNotNil(FlowSourceMarks(file: added, side: .target))
    }

    // MARK: Coverage

    func testUntestedLinesFollowTheNoisePolicy() throws {
        let function = ExplainFixture.shippingTotal(conditionNoise: .formatting)
        let file = file(diff: nil, functions: [function])
        let coverage = coverage(of: function, statuses: ["i": .uncovered, "x": .partiallyCovered])

        let shown = try XCTUnwrap(FlowSourceMarks(file: file, side: .target, coverage: coverage))
        XCTAssertEqual(Set(shown.marks.filter { $0.kind == .untested }.map(\.line)), [4, 5])

        let hidden = try XCTUnwrap(FlowSourceMarks(
            file: file,
            side: .target,
            coverage: coverage,
            noise: .hideFormatting
        ))
        XCTAssertEqual(hidden.marks.filter { $0.kind == .untested }, [], "Delta badges no hidden change")
    }

    func testCoverageOfFunctionsSharingAnIDAllCounts() throws {
        let file = file(diff: nil, functions: [ExplainFixture.shippingTotal])
        let first = coverage(statuses: ["i": .uncovered]).functions
        let second = coverage(statuses: ["x": .partiallyCovered]).functions
        let coverage = FlowCoverageReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("head"),
            functions: first + second
        )

        let marks = try XCTUnwrap(FlowSourceMarks(file: file, side: .target, coverage: coverage))
        XCTAssertEqual(Set(marks.marks.filter { $0.kind == .untested }.map(\.line)), [4, 5])
    }

    func testCoverageMarksUntestedTargetLines() throws {
        let file = file(diff: nil, functions: [ExplainFixture.shippingTotal])
        let coverage = coverage(statuses: ["i": .uncovered, "x": .partiallyCovered, "ret": .covered, "g": .unknown])

        let target = try XCTUnwrap(FlowSourceMarks(file: file, side: .target, coverage: coverage))
        XCTAssertEqual(target.marks(onLine: 4), [Mark(kind: .modified, line: 4), Mark(kind: .untested, line: 4)])
        XCTAssertEqual(target.marks(onLine: 5), [Mark(kind: .affected, line: 5), Mark(kind: .untested, line: 5)])
        XCTAssertEqual(target.marks(onLine: 9), [Mark(kind: .affected, line: 9)], "Covered")
        XCTAssertEqual(target.marks(onLine: 1), [Mark(kind: .added, line: 1)], "Unknown")
        XCTAssertEqual(target.marks.count { $0.kind == .untested }, 2)

        let base = try XCTUnwrap(FlowSourceMarks(file: file, side: .base, coverage: coverage))
        XCTAssertFalse(base.marks.contains { $0.kind == .untested }, "Coverage speaks for the target")
    }

    // MARK: Determinism and reading

    func testMarksAreTheSameWhateverOrderTheInputsCome() throws {
        let diff = "@@ -9 +9,0 @@\n-print(fee)\n@@ -1,0 +2 @@\n+guard\n@@ -4 +5 @@\n-a\n+b"
        let reordered = "@@ -4 +5 @@\n-a\n+b\n@@ -1,0 +2 @@\n+guard\n@@ -9 +9,0 @@\n-print(fee)"
        let functions = [ExplainFixture.shippingTotal, ExplainFixture.function(
            "other",
            nodes: [.init(name: "o", state: .affected, label: "o()", lines: 11 ... 11)]
        )]
        let coverage = coverage(statuses: ["i": .uncovered, "x": .uncovered])
        let first = try XCTUnwrap(FlowSourceMarks(
            file: file(diff: diff, functions: functions),
            side: .target,
            coverage: coverage
        ))
        let second = try XCTUnwrap(FlowSourceMarks(
            file: file(diff: reordered, functions: functions.reversed()),
            side: .target,
            coverage: coverage
        ))

        XCTAssertEqual(first, second)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try encoder.encode(first), try encoder.encode(second))
        let keys = first.marks.map { mark in
            [mark.line, mark.isBetweenLines ? 0 : 1, Mark.Kind.allCases.firstIndex(of: mark.kind) ?? 0]
        }
        XCTAssertEqual(keys, keys.sorted { $0.lexicographicallyPrecedes($1) }, "Sorted by line, gap first, then kind")
    }

    func testMarksSortAndDropDuplicatesWhenMadeDirectly() {
        let marks = FlowSourceMarks(path: "A.swift", side: .target, lineCount: 4, marks: [
            Mark(kind: .untested, line: 2),
            Mark(kind: .modified, line: 2),
            Mark(kind: .removed, line: 2, isBetweenLines: true),
            Mark(kind: .modified, line: 2),
            Mark(kind: .added, line: 0)
        ])

        XCTAssertEqual(marks.marks, [
            Mark(kind: .added, line: 0),
            Mark(kind: .removed, line: 2, isBetweenLines: true),
            Mark(kind: .modified, line: 2),
            Mark(kind: .untested, line: 2)
        ])
        XCTAssertEqual(marks.marks(onLine: 1), [])
        XCTAssertEqual(marks.marks(onLine: 2).count, 3)
    }

    func testEachMarkedLineReadsAsText() {
        let marks = FlowSourceMarks(path: "A.swift", side: .target, lineCount: 6, marks: [
            Mark(kind: .added, line: 0),
            Mark(kind: .removed, line: 2, isBetweenLines: true),
            Mark(kind: .modified, line: 2),
            Mark(kind: .untested, line: 2),
            Mark(kind: .removed, line: 4, isBetweenLines: true),
            Mark(kind: .affected, line: 5),
            Mark(kind: .removed, line: 6, isBetweenLines: true)
        ])

        XCTAssertEqual(marks.accessibilityText(forLine: 0), "Line 1: added")
        XCTAssertNil(marks.accessibilityText(forLine: 1))
        XCTAssertEqual(marks.accessibilityText(forLine: 2), "Line 3: lines removed above; modified, untested")
        XCTAssertEqual(marks.accessibilityText(forLine: 4), "Line 5: lines removed above")
        XCTAssertEqual(marks.accessibilityText(forLine: 5), "Line 6: affected")
        XCTAssertEqual(marks.accessibilityText(forLine: 6), "End of file: lines removed")
        XCTAssertEqual(Mark.Kind.allCases.map(\.spokenName), ["added", "removed", "modified", "affected", "untested"])
    }

    func testMarksOfALargeFileAreQuick() throws {
        let lines = 4000
        let nodes = (1 ... lines / 2).map { index in
            ExplainFixture.Node(
                name: "n\(index)",
                state: index.isMultiple(of: 3) ? .affected : .retained,
                label: "n\(index)()",
                lines: (index * 2 - 1) ... (index * 2)
            )
        }
        let outer = ExplainFixture.Node(name: "outer", state: .modified, kind: .condition, lines: 1 ... lines)
        let function = ExplainFixture.function(lines: 1 ... lines, nodes: [outer] + nodes)
        let diff = (0 ..< 500).map { "@@ -\($0 * 8 + 1) +\($0 * 8 + 1) @@\n-a\n+b" }.joined(separator: "\n")
        let text = (1 ... lines).map { "line \($0)" }.joined(separator: "\n")
        let file = FileFlowDelta(
            comparison: FileComparison(
                old: snapshot("base", text),
                new: snapshot("head", text),
                unifiedDiff: diff
            ),
            entityChanges: [function.entityChange],
            functionDeltas: [function]
        )

        let start = Date()
        let marks = try XCTUnwrap(FlowSourceMarks(file: file, side: .target))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "Marks for a 4,000-line function take under 2 s in debug")
        XCTAssertEqual(marks.marks(onLine: 0), [Mark(kind: .modified, line: 0)])
        XCTAssertEqual(marks.marks(onLine: 5), [Mark(kind: .affected, line: 5)])
    }

    // MARK: Fixtures

    private func snapshot(_ revision: String, _ text: String) -> SourceSnapshot {
        SourceSnapshot(path: ExplainFixture.path, revision: RevisionIdentity(revision), language: .swift, text: text)
    }

    /// The fixture's file, its texts ending in `ending`.
    private func file(diff: String?, functions: [FunctionFlowDelta], ending: String = "") -> FileFlowDelta {
        FileFlowDelta(
            comparison: FileComparison(
                old: snapshot("base", ExplainFixture.oldText + ending),
                new: snapshot("head", ExplainFixture.newText + ending),
                unifiedDiff: diff
            ),
            entityChanges: functions.map(\.entityChange),
            functionDeltas: functions
        )
    }

    private func textFile(old: String, new: String, diff: String?) -> FileFlowDelta {
        FileFlowDelta(
            comparison: FileComparison(old: snapshot("base", old), new: snapshot("head", new), unifiedDiff: diff),
            entityChanges: [],
            functionDeltas: []
        )
    }

    /// Coverage of `function` with each named node's status; other changed nodes are left out.
    private func coverage(
        of function: FunctionFlowDelta = ExplainFixture.shippingTotal,
        statuses: [String: CoverageStatus]
    ) -> FlowCoverageReport {
        let nodes = statuses.keys.sorted().compactMap { name -> NodeCoverage? in
            let id = ExplainFixture.deltaID(name)
            guard let delta = function.nodes.first(where: { $0.id == id }), let status = statuses[name] else {
                return nil
            }
            return NodeCoverage(
                id: id,
                state: delta.state,
                status: status,
                label: delta.new?.label ?? name,
                line: delta.new?.sourceRanges.first?.start.line
            )
        }
        return FlowCoverageReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("head"),
            functions: [
                FunctionCoverage(id: function.id, name: "shippingTotal", path: ExplainFixture.path, nodes: nodes)
            ]
        )
    }
}
