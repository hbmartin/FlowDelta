import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class InterdiffRendererTests: XCTestCase {
    private func change(_ kind: EntityChangeKind, _ name: String, path: String) -> FlowInterdiffChange {
        FlowInterdiffChange(kind: kind, path: path, qualifiedName: name, functionID: StableID(rawValue: "f.\(name)"))
    }

    private func node(
        _ id: String,
        _ change: FlowInterdiffNodeChange,
        previous: String? = nil,
        current: String? = nil,
        line: Int = 1,
        rebased: Bool = false
    ) -> FlowInterdiffNode {
        FlowInterdiffNode(
            id: StableID(rawValue: id),
            change: change,
            kind: .basicBlock,
            previousLabel: previous,
            currentLabel: current,
            previousLine: previous == nil ? nil : line,
            currentLine: current == nil ? nil : line,
            rebased: rebased
        )
    }

    private func row(
        _ name: String,
        path: String,
        marker: FlowInterdiffMarker,
        previous: EntityChangeKind? = .modified,
        current: EntityChangeKind? = .modified,
        comparison: FlowInterdiffComparison? = .flow,
        reasons: [FlowInterdiffReason] = [],
        nodes: [FlowInterdiffNode] = [],
        differing: Int? = nil
    ) -> FlowInterdiffRow {
        FlowInterdiffRow(
            id: StableID(rawValue: "row.\(name)"),
            marker: marker,
            path: path,
            qualifiedName: name,
            previous: previous.map { change($0, name, path: path) },
            current: current.map { change($0, name, path: path) },
            comparison: comparison,
            reasons: reasons,
            nodes: nodes,
            differingNodeCount: differing
        )
    }

    private var interdiff: FlowInterdiff {
        let cart = "Sources/Cart.swift"
        let orders = "Sources/Orders.swift"
        return FlowInterdiff(
            previous: FlowInterdiffRange(base: RevisionIdentity("base1"), target: RevisionIdentity("head1")),
            current: FlowInterdiffRange(base: RevisionIdentity("base2"), target: RevisionIdentity("head2")),
            rows: [
                row(
                    "auditOrder(id: Int)",
                    path: orders,
                    marker: .differs,
                    reasons: [.statements, .baseMoved],
                    nodes: [node(
                        "valid",
                        .modified,
                        previous: "let valid = id > 0",
                        current: "let valid = id >= 0",
                        rebased: true
                    )]
                ),
                row("discount(price: Int)", path: orders, marker: .dropped, current: nil, comparison: nil),
                row("roundedTotal(value: Int)", path: orders, marker: .introduced, previous: nil, comparison: nil),
                row(
                    "total()",
                    path: cart,
                    marker: .differs,
                    reasons: [.statements],
                    nodes: [
                        node("guard", .added, current: "guard !items.isEmpty else", line: 2),
                        node("return", .removed, previous: "return 0", line: 3)
                    ],
                    differing: 3
                ),
                row("big()", path: cart, marker: .differs, current: .removed, comparison: .body, reasons: [.body])
            ],
            unchangedCount: 2,
            diagnostics: [AnalysisDiagnostic(
                severity: .warning,
                code: .resourceLimit,
                message: "Compared whole bodies of big(): 20 syntax nodes exceed the limit of 10.",
                path: cart
            )]
        )
    }

    func testTextListsRowsInRangeDiffStyleGroupedByFile() {
        let expected = """
        Interdiff: base1..head1 → base2..head2
        Rebased from base1 onto base2: differences that come only from the new base are marked (rebased).
        = same change · ! different change · < only in the previous iteration · > only in the new iteration

        Sources/Cart.swift
          1: ! big() (was modified, now removed; bodies differ, compared whole bodies)
          2: ! total() (3 nodes differ, 2 listed)
               + `guard !items.isEmpty else`
               - `return 0`

        Sources/Orders.swift
          3: ! auditOrder(id: Int) (1 node differs, all from the base move)
               ~ `let valid = id > 0` → `let valid = id >= 0` (rebased)
          4: < discount(price: Int) (modified only in the previous iteration)
          5: > roundedTotal(value: Int) (modified only in the new iteration)

        2 functions have the same change in both iterations and are not listed.

        Notes:
          warning: Compared whole bodies of big(): 20 syntax nodes exceed the limit of 10.

        """

        XCTAssertEqual(InterdiffRenderer().text(interdiff), expected)
    }

    func testMarkdownUsesCodeSpansAndEscapesNotes() {
        let expected = """
        ## Interdiff `base1..head1` → `base2..head2`

        Rebased from `base1` onto `base2`: differences that come only from the new base are marked *rebased*.

        `=` same change · `!` different change · `<` only in the previous iteration · `>` only in the new iteration

        ### `Sources/Cart.swift`

        - **1** `!` `big()` — was modified, now removed; bodies differ, compared whole bodies
        - **2** `!` `total()` — 3 nodes differ, 2 listed
          - `+` `guard !items.isEmpty else`
          - `-` `return 0`

        ### `Sources/Orders.swift`

        - **3** `!` `auditOrder(id: Int)` — 1 node differs, all from the base move
          - `~` `let valid = id > 0` → `let valid = id >= 0` *(rebased)*
        - **4** `<` `discount(price: Int)` — modified only in the previous iteration
        - **5** `>` `roundedTotal(value: Int)` — modified only in the new iteration

        2 functions have the same change in both iterations and are not listed.

        > **Interdiff warning:** Compared whole bodies of big(): 20 syntax nodes exceed the limit of 10.

        """

        XCTAssertEqual(InterdiffRenderer().markdown(interdiff), expected)
    }

    func testSameRowsAreListedWhenIncludedAndOtherReasonsAreNamed() {
        let path = "a.swift"
        let interdiff = FlowInterdiff(
            previous: FlowInterdiffRange(base: RevisionIdentity("b"), target: RevisionIdentity("h1")),
            current: FlowInterdiffRange(base: RevisionIdentity("b"), target: RevisionIdentity("h2")),
            rows: [
                row("a()", path: path, marker: .same),
                row("b()", path: path, marker: .differs, reasons: [.controlFlow, .declaration]),
                row("c()", path: path, marker: .differs, reasons: [.baseMoved])
            ],
            unchangedCount: 1
        )

        let text = InterdiffRenderer().text(interdiff)

        XCTAssertTrue(text.contains("  1: = a()\n"), text)
        XCTAssertTrue(text.contains("  2: ! b() (control flow differs; declaration differs)\n"), text)
        XCTAssertTrue(text.contains("  3: ! c() (base moved)\n"), text)
        XCTAssertFalse(text.contains("Rebased"), text)
        XCTAssertFalse(text.contains("not listed"), text)
    }

    func testEmptyInterdiffsSaySoPlainly() {
        let range = FlowInterdiffRange(base: RevisionIdentity("b"), target: RevisionIdentity("h"))
        let none = FlowInterdiff(previous: range, current: range, rows: [], unchangedCount: 0)
        let same = FlowInterdiff(previous: range, current: range, rows: [], unchangedCount: 1)

        XCTAssertTrue(InterdiffRenderer().text(none).contains("\nNeither iteration changes a function.\n"))
        XCTAssertTrue(InterdiffRenderer().text(same).contains(
            "\n1 function has the same change in both iterations and is not listed.\n"
        ))
        XCTAssertTrue(InterdiffRenderer().markdown(none).contains("\nNeither iteration changes a function.\n"))
    }

    func testControlCharactersAndBackticksAreEscapedInLabelsAndNames() {
        let path = "we\u{1B}ird.swift"
        let interdiff = FlowInterdiff(
            previous: FlowInterdiffRange(base: RevisionIdentity("b"), target: RevisionIdentity("h1")),
            current: FlowInterdiffRange(base: RevisionIdentity("b"), target: RevisionIdentity("h2")),
            rows: [row(
                "f\u{7}()",
                path: path,
                marker: .differs,
                reasons: [.statements],
                nodes: [node("n", .added, current: "print(`x`)\n  \u{1B}[2J")]
            )],
            unchangedCount: 0
        )

        let text = InterdiffRenderer().text(interdiff)
        let markdown = InterdiffRenderer().markdown(interdiff)

        XCTAssertFalse(text.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{7}" })
        XCTAssertFalse(markdown.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{7}" })
        XCTAssertTrue(text.contains("we\\u{1B}ird.swift\n"), text)
        XCTAssertTrue(text.contains("1: ! f\\u{7}() (1 node differs)"), text)
        XCTAssertTrue(text.contains("+ ``print(`x`) \\u{1B}[2J``"), text)
        XCTAssertTrue(markdown.contains("`` print(`x`) \\u{1B}[2J ``") || markdown
            .contains("``print(`x`) \\u{1B}[2J``"))
    }

    func testALocationDifferenceNamesThePreviousFile() {
        let moved = FlowInterdiffRow(
            id: StableID(rawValue: "row.moved"),
            marker: .differs,
            path: "Sources/C.swift",
            qualifiedName: "discount()",
            previous: change(.moved, "discount()", path: "Sources/B.swift"),
            current: change(.moved, "discount()", path: "Sources/C.swift"),
            comparison: .flow,
            reasons: [.location]
        )
        let range = FlowInterdiffRange(base: RevisionIdentity("b"), target: RevisionIdentity("h"))
        let interdiff = FlowInterdiff(previous: range, current: range, rows: [moved], unchangedCount: 0)

        XCTAssertTrue(
            InterdiffRenderer().text(interdiff).contains("  1: ! discount() (file differs, was Sources/B.swift)\n")
        )
        XCTAssertTrue(
            InterdiffRenderer().markdown(interdiff).contains("`discount()` — file differs, was `Sources/B.swift`\n")
        )
    }

    func testRebasedWordingCountsStatementsATruncatedRowDoesNotList() {
        let path = "a.swift"
        let truncated = FlowInterdiffRow(
            id: StableID(rawValue: "row.t"),
            marker: .differs,
            path: path,
            qualifiedName: "t()",
            previous: change(.modified, "t()", path: path),
            current: change(.modified, "t()", path: path),
            comparison: .flow,
            reasons: [.statements, .baseMoved],
            nodes: [node("x", .modified, previous: "x = 1", current: "x = 2", rebased: true)],
            differingNodeCount: 3,
            rebasedNodeCount: 3
        )
        let range = FlowInterdiffRange(base: RevisionIdentity("b"), target: RevisionIdentity("h"))
        let interdiff = FlowInterdiff(previous: range, current: range, rows: [truncated], unchangedCount: 0)

        XCTAssertTrue(
            InterdiffRenderer().text(interdiff).contains("(3 nodes differ, 1 listed, all from the base move)\n")
        )
    }

    func testLongStatementsAreCutAfterTheirControlCharactersAreEscaped() throws {
        let label = String(repeating: "a", count: 56) + "\u{1B}\u{1B}"
        let range = FlowInterdiffRange(base: RevisionIdentity("b"), target: RevisionIdentity("h"))
        let interdiff = FlowInterdiff(
            previous: range,
            current: range,
            rows: [row("f()", path: "a.swift", marker: .differs, reasons: [.statements], nodes: [
                node("n", .added, current: label)
            ])],
            unchangedCount: 0
        )

        let line = try XCTUnwrap(InterdiffRenderer().text(interdiff).split(separator: "\n")
            .first { $0.contains("+ `") })
        let span = line.drop { $0 != "`" }.dropFirst().dropLast()

        XCTAssertEqual(DisplayWidth.columns(of: span), 60)
        XCTAssertTrue(span.hasSuffix("…"), String(span))
    }

    func testJSONRoundTripsWithSortedKeysAndATrailingNewline() throws {
        let json = try InterdiffRenderer().json(interdiff)

        XCTAssertTrue(json.hasSuffix("}\n"))
        XCTAssertTrue(json.contains("\"schemaVersion\" : 1"))
        XCTAssertEqual(try JSONDecoder().decode(FlowInterdiff.self, from: Data(json.utf8)), interdiff)
        XCTAssertEqual(try InterdiffRenderer().json(interdiff), json)
    }

    /// The rows of the files at two spellings of one path, whose accent is composed two ways, go under a heading
    /// each, in the order of the paths' bytes.
    func testRowsOfTheFilesAtTwoSpellingsOfAPathGoUnderAHeadingEach() {
        let decomposed = "\(PathSpellings.decomposed)/a.go"
        let precomposed = "\(PathSpellings.precomposed)/a.go"
        let twins = FlowInterdiff(
            previous: interdiff.previous,
            current: interdiff.current,
            rows: [
                row("A()", path: precomposed, marker: .dropped, current: nil, comparison: nil),
                row("B()", path: decomposed, marker: .dropped, current: nil, comparison: nil),
                row("C()", path: precomposed, marker: .introduced, previous: nil, comparison: nil),
                row("D()", path: decomposed, marker: .introduced, previous: nil, comparison: nil)
            ],
            unchangedCount: 0,
            diagnostics: []
        )

        let text = PathSpellings.spelled(InterdiffRenderer().text(twins))
        let markdown = PathSpellings.spelled(InterdiffRenderer().markdown(twins))

        XCTAssertTrue(text.hasSuffix(#"""
        cafe\u{301}/a.go
          1: < B() (modified only in the previous iteration)
          2: > D() (modified only in the new iteration)

        caf\u{e9}/a.go
          3: < A() (modified only in the previous iteration)
          4: > C() (modified only in the new iteration)

        """#), text)
        XCTAssertTrue(markdown.hasSuffix(#"""
        ### `cafe\u{301}/a.go`

        - **1** `<` `B()` — modified only in the previous iteration
        - **2** `>` `D()` — modified only in the new iteration

        ### `caf\u{e9}/a.go`

        - **3** `<` `A()` — modified only in the previous iteration
        - **4** `>` `C()` — modified only in the new iteration

        """#), markdown)
    }

    func testRenderingIgnoresTheOrderRowsWereGivenIn() {
        let shuffled = FlowInterdiff(
            previous: interdiff.previous,
            current: interdiff.current,
            rows: interdiff.rows.reversed(),
            unchangedCount: interdiff.unchangedCount,
            diagnostics: interdiff.diagnostics.reversed()
        )

        XCTAssertEqual(InterdiffRenderer().text(shuffled), InterdiffRenderer().text(interdiff))
        XCTAssertEqual(InterdiffRenderer().markdown(shuffled), InterdiffRenderer().markdown(interdiff))
    }
}
