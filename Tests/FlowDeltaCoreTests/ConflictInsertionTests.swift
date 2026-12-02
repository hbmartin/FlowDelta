import FlowDeltaCore
import XCTest

/// Where added code stands in the base: the lines it touches, and the kept statement it is added at.
final class ConflictInsertionTests: XCTestCase {
    private typealias Fixture = ConflictFixture

    /// `drain()`:
    ///
    ///     20  func drain() {
    ///     21      var n = 10       s1
    ///     22      while n > 0 {    s2, lines 22–25
    ///     23          n -= 1       s3
    ///     24          log(n)       s4
    ///     25      }
    ///     26      done()           s5
    ///     27  }
    private let drain = Fixture.Function(
        name: "drain",
        qualifiedName: "drain()",
        container: [],
        lines: 20 ... 27,
        statements: [
            Fixture.Statement(id: "s1", label: "var n = 10", lines: 21 ... 21),
            Fixture.Statement(id: "s2", kind: .condition, label: "while n > 0", lines: 22 ... 25),
            Fixture.Statement(id: "s3", label: "n -= 1", lines: 23 ... 23),
            Fixture.Statement(id: "s4", label: "log(n)", lines: 24 ... 24),
            Fixture.Statement(id: "s5", label: "done()", lines: 26 ... 26)
        ],
        edges: [
            Fixture.Edge(source: "entry", target: "s1"),
            Fixture.Edge(source: "s1", target: "s2"),
            Fixture.Edge(source: "s2", target: "s3", kind: .conditionTrue),
            Fixture.Edge(source: "s3", target: "s4"),
            Fixture.Edge(source: "s4", target: "s2", kind: .loopBack),
            Fixture.Edge(source: "s2", target: "s5", kind: .conditionFalse),
            Fixture.Edge(source: "s5", target: "exit")
        ],
        data: [
            Fixture.Use(symbol: "n", definition: "s1", use: "s2"),
            Fixture.Use(symbol: "n", definition: "s1", use: "s3"),
            Fixture.Use(symbol: "n", definition: "s3", use: "s4")
        ]
    )

    /// `pick(flag:)`:
    ///
    ///     30  func pick(flag: Bool) {
    ///     31      if flag {        s1, lines 31–35
    ///     32          a()          s2
    ///     33      } else {
    ///     34          b()          s3
    ///     35      }
    ///     36      c()              s4
    ///     37  }
    private let pick = Fixture.Function(
        name: "pick",
        qualifiedName: "pick(flag:)",
        container: [],
        lines: 30 ... 37,
        statements: [
            Fixture.Statement(id: "s1", kind: .condition, label: "if flag", lines: 31 ... 35),
            Fixture.Statement(id: "s2", label: "a()", lines: 32 ... 32),
            Fixture.Statement(id: "s3", label: "b()", lines: 34 ... 34),
            Fixture.Statement(id: "s4", label: "c()", lines: 36 ... 36)
        ],
        edges: [
            Fixture.Edge(source: "entry", target: "s1"),
            Fixture.Edge(source: "s1", target: "s2", kind: .conditionTrue),
            Fixture.Edge(source: "s1", target: "s3", kind: .conditionFalse),
            Fixture.Edge(source: "s2", target: "s4"),
            Fixture.Edge(source: "s3", target: "s4"),
            Fixture.Edge(source: "s4", target: "exit")
        ],
        data: []
    )

    /// The preview of `function` with `left` adding code, moving the kept statements in `moved`, and `right`
    /// modifying statements.
    private func preview(
        _ function: Fixture.Function,
        adding addition: Fixture.Addition,
        moving moved: [String: ClosedRange<Int>] = [:],
        modifying modified: [String: String]
    ) throws -> FlowConflictPreview {
        try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [
                Fixture.delta(function, branch: "left", Fixture.Edit(added: [addition], moved: moved))
            ]),
            right: Fixture.report("right", functions: [
                Fixture.delta(function, branch: "right", Fixture.Edit(modified: modified))
            ])
        )
    }

    // MARK: Lines

    func testCodeAddedAtTheEndOfALoopBodyTouchesTheLastStatementAndTheClosingBrace() throws {
        // The added code runs into the loop header, but in the text it sits before the closing brace.
        let flush = Fixture.Addition(id: "b1", label: "flush()", after: "s4", line: 25)

        let atLastStatement = try preview(drain, adding: flush, modifying: ["s4": "log(n, level: 1)"])
        let finding = try XCTUnwrap(atLastStatement.findings.first)
        XCTAssertEqual(atLastStatement.findings.count, 1, "\(atLastStatement.findings.map(\.kind))")
        XCTAssertEqual(finding.kind, .textualOverlap)
        XCTAssertEqual(finding.confidence, .low)
        XCTAssertEqual(
            finding.prompt,
            "Both branches edit line 25 of `Sources/Cart.swift` in `drain`. Check how the edits combine."
        )

        let atLoopHeader = try preview(drain, adding: flush, modifying: ["s1": "var n = 20"])
        XCTAssertEqual(atLoopHeader.findings, [], "The loop header's lines are not where the code was added.")
    }

    func testCodeAddedAtTheEndOfAThenBlockTouchesTheLinesBeforeTheElse() throws {
        // The added code runs into the statement after the `if`, but in the text it sits before `} else {`.
        let added = Fixture.Addition(id: "b1", label: "x()", after: "s2", line: 33)

        let atThenBlock = try preview(pick, adding: added, modifying: ["s2": "a(1)"])
        let finding = try XCTUnwrap(atThenBlock.findings.first)
        XCTAssertEqual(atThenBlock.findings.map(\.kind), [.textualOverlap])
        XCTAssertTrue(finding.prompt.contains("line 33 of"), finding.prompt)

        let afterIf = try preview(pick, adding: added, modifying: ["s4": "c(1)"])
        XCTAssertEqual(afterIf.findings, [], "The statement after the `if` is not where the code was added.")

        let elseBlock = try preview(pick, adding: added, modifying: ["s3": "b(1)"])
        XCTAssertEqual(elseBlock.findings, [], "`} else {` stands between the added code and the else block.")
    }

    func testCodeAddedAtTheStartOfABlockTouchesTheLineBeforeTheFirstStatement() throws {
        let added = Fixture.Addition(id: "b1", label: "check(n)", before: "s3")

        let result = try preview(drain, adding: added, modifying: ["s3": "n -= 2"])

        XCTAssertEqual(result.findings.map(\.kind), [.textualOverlap])
        XCTAssertTrue(result.findings.first?.prompt.contains("line 24 of") == true, "\(result.findings)")
    }

    func testLinesAddedBeforeCodeAtTheEndOfALoopBodyKeepItInsideTheLoop() throws {
        // The branch adds a blank line, a comment and `flush()` after `log(n)`, on lines 26–28, which moves the
        // closing brace and `done()` down three lines.
        let flush = Fixture.Addition(id: "b1", label: "flush()", after: "s4", line: 27)
        let moved = ["s2": 22 ... 28, "s5": 29 ... 29]

        let atDone = try preview(drain, adding: flush, moving: moved, modifying: ["s5": "done(1)"])
        XCTAssertEqual(atDone.findings, [], "`done()` comes after the loop's closing brace.")

        let atLastStatement = try preview(drain, adding: flush, moving: moved, modifying: ["s4": "log(n, level: 1)"])
        XCTAssertEqual(atLastStatement.findings.map(\.kind), [.textualOverlap])
        XCTAssertTrue(atLastStatement.findings.first?.prompt.contains("line 25 of") == true, "\(atLastStatement)")
    }

    func testLinesAddedBeforeCodeAtTheEndOfAFunctionKeepItInsideTheFunction() throws {
        // The branch adds a blank line, a comment and `d()` after `c()`, on lines 38–40; in the base, `rate`
        // follows the function on lines 39–40.
        let added = Fixture.Addition(id: "b1", label: "d()", after: "s4", line: 39)
        let rate = Fixture.entity(
            "rate",
            qualifiedName: "rate",
            path: Fixture.cartPath,
            container: [],
            lines: 38 ... 39,
            kind: .topLevelBinding
        )
        let afterFunction = try FlowConflictPreview.make(
            left: Fixture.report(
                "left",
                functions: [Fixture.delta(pick, branch: "left", Fixture.Edit(added: [added]))]
            ),
            right: Fixture.report("right", functions: [], entities: [
                EntityChange(kind: .modified, old: rate, new: rate, confidence: nil)
            ])
        )
        XCTAssertEqual(afterFunction.findings, [], "`rate` comes after the function's closing brace.")

        let atLastStatement = try preview(pick, adding: added, modifying: ["s4": "c(1)"])
        XCTAssertEqual(atLastStatement.findings.map(\.kind), [.textualOverlap])
        XCTAssertTrue(atLastStatement.findings.first?.prompt.contains("line 37 of") == true, "\(atLastStatement)")
    }

    // MARK: Unreachable code

    func testCodeAddedAfterAReturnStandsAtTheStatementBeforeIt() throws {
        let shippingTotal = Fixture.shippingTotal
        let printing = Fixture.Addition(id: "b1", label: "print(total)", after: "s7", line: 11, detached: true)

        let modifyingReturn = try preview(shippingTotal, adding: printing, modifying: ["s7": "return total * 2"])
        let overlap = try XCTUnwrap(modifyingReturn.findings.first)
        XCTAssertEqual(modifyingReturn.findings.count, 1, "\(modifyingReturn.findings.map(\.kind))")
        XCTAssertEqual(overlap.kind, .textualOverlap)
        XCTAssertEqual(overlap.left.label, "print(total)")
        XCTAssertEqual(overlap.left.state, .added)
        XCTAssertTrue(overlap.prompt.contains("line 11 of"), overlap.prompt)

        let logging = Fixture.Addition(id: "c1", label: "log(total)", after: "s7", line: 11, detached: true)
        let bothAdding = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [
                Fixture.delta(shippingTotal, branch: "left", Fixture.Edit(added: [printing]))
            ]),
            right: Fixture.report("right", functions: [
                Fixture.delta(shippingTotal, branch: "right", Fixture.Edit(added: [logging]))
            ])
        )
        let same = try XCTUnwrap(bothAdding.findings.first)
        XCTAssertEqual(bothAdding.findings.count, 1, "\(bothAdding.findings.map(\.kind))")
        XCTAssertEqual(same.kind, .sameStatement)
        XCTAssertEqual(same.confidence, .medium)
        XCTAssertEqual(same.baseNodeIDs, [shippingTotal.id("s7")])
        XCTAssertEqual(same.left.label, "print(total)")
        XCTAssertEqual(same.right.label, "log(total)")
    }
}
