import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

/// The conflict preview renderer names the base and both branches, then lists findings by file and function.
final class ConflictPreviewRendererTests: XCTestCase {
    private static let cart = "Sources/Cart.swift"
    private static let checkout = "Sources/Checkout.swift"

    private func location(
        _ path: String,
        line: Int?,
        _ label: String,
        _ state: DeltaState = .modified
    ) -> FlowConflictLocation {
        let range = line.map { line in
            SourceRange(
                start: SourceLocation(utf8Offset: line * 100, utf16Offset: line * 100, line: line, utf16Column: 0),
                end: SourceLocation(utf8Offset: line * 100 + 9, utf16Offset: line * 100 + 9, line: line, utf16Column: 9)
            )
        }
        return FlowConflictLocation(path: path, range: range, label: label, state: state)
    }

    private var preview: FlowConflictPreview {
        FlowConflictPreview(
            base: RevisionIdentity("abc123"),
            left: RevisionIdentity("feature-a"),
            right: RevisionIdentity("feature-b"),
            findings: [
                FlowConflictFinding(
                    id: StableID(rawValue: "f3"),
                    kind: .textualOverlap,
                    confidence: .medium,
                    path: Self.cart,
                    left: location(Self.cart, line: 40, "rate"),
                    right: location(Self.cart, line: 40, "rate"),
                    prompt: "Both branches edit lines 41–42 of `Sources/Cart.swift`. Check how the edits combine."
                ),
                FlowConflictFinding(
                    id: StableID(rawValue: "f2"),
                    kind: .callInterference,
                    confidence: .low,
                    path: Self.checkout,
                    functionName: "checkout()",
                    symbol: "shippingTotal",
                    left: location(Self.cart, line: 1, "Cart.shippingTotal(items:)"),
                    right: location(Self.checkout, line: 21, "let total = cart.shippingTotal(items: items)", .added),
                    prompt: "The left branch changes what `shippingTotal` does, and the right branch adds a call to "
                        + "it in `checkout`. Check that the call still gets what it expects."
                ),
                FlowConflictFinding(
                    id: StableID(rawValue: "f1"),
                    kind: .sameStatement,
                    confidence: .high,
                    path: Self.cart,
                    functionName: "Cart.shippingTotal(items:)",
                    left: location(Self.cart, line: 6, "total += price * 2"),
                    right: location(Self.cart, line: 6, "total += price + tax"),
                    prompt: "Both branches change `total += price` in `shippingTotal`. Check the combined result."
                )
            ],
            omittedCount: 2
        )
    }

    func testTextNamesTheRevisionsAndGroupsFindingsByFileThenFunction() {
        XCTAssertEqual(ConflictPreviewRenderer().text(preview), """
        Merge review prompts: base abc123, left feature-a, right feature-b
        3 findings (2 more not shown). They point at code to read together; they do not predict the merge.

        Sources/Cart.swift
          Cart.shippingTotal(items:)
            [same statement, high] Both branches change `total += price` in `shippingTotal`. Check the combined result.
              left:  modified at Sources/Cart.swift:7  total += price * 2
              right: modified at Sources/Cart.swift:7  total += price + tax
          (outside functions)
            [textual overlap, medium] Both branches edit lines 41–42 of `Sources/Cart.swift`. Check how the edits \
        combine.
              left:  modified at Sources/Cart.swift:41  rate
              right: modified at Sources/Cart.swift:41  rate

        Sources/Checkout.swift
          checkout()
            [call interference, low] The left branch changes what `shippingTotal` does, and the right branch adds \
        a call to it in `checkout`. Check that the call still gets what it expects.
              left:  modified at Sources/Cart.swift:2  Cart.shippingTotal(items:)
              right: added at Sources/Checkout.swift:22  let total = cart.shippingTotal(items: items)

        """)
    }

    func testMarkdownUsesHeadingsAndCodeSpans() {
        XCTAssertEqual(ConflictPreviewRenderer().markdown(preview), """
        ## Merge review prompts

        Base `abc123`, left `feature-a`, right `feature-b`. 3 findings (2 more not shown). They point at code to read \
        together; they do not predict the merge.

        ### `Sources/Cart.swift`

        #### `Cart.shippingTotal(items:)`

        - **Same statement** (high confidence): Both branches change `total += price` in `shippingTotal`. Check the \
        combined result.
          - Left: modified at `Sources/Cart.swift:7`: `total += price * 2`
          - Right: modified at `Sources/Cart.swift:7`: `total += price + tax`

        #### Outside functions

        - **Textual overlap** (medium confidence): Both branches edit lines 41–42 of `Sources/Cart.swift`. Check how \
        the edits combine.
          - Left: modified at `Sources/Cart.swift:41`: `rate`
          - Right: modified at `Sources/Cart.swift:41`: `rate`

        ### `Sources/Checkout.swift`

        #### `checkout()`

        - **Call interference** (low confidence): The left branch changes what `shippingTotal` does, and the right \
        branch adds a call to it in `checkout`. Check that the call still gets what it expects.
          - Left: modified at `Sources/Cart.swift:2`: `Cart.shippingTotal(items:)`
          - Right: added at `Sources/Checkout.swift:22`: `let total = cart.shippingTotal(items: items)`

        """)
    }

    func testAnEmptyPreviewSaysWhatWasCompared() {
        let empty = FlowConflictPreview(
            base: RevisionIdentity("abc123"),
            left: RevisionIdentity("feature-a"),
            right: RevisionIdentity("feature-b"),
            findings: []
        )

        XCTAssertEqual(ConflictPreviewRenderer().text(empty), """
        Merge review prompts: base abc123, left feature-a, right feature-b
        No findings: the analysis sees no statement, data, decision, call, declaration or line that both branches \
        change.

        """)
        XCTAssertTrue(ConflictPreviewRenderer().markdown(empty).hasSuffix("""
        No findings: the analysis sees no statement, data, decision, call, declaration or line that both branches \
        change.

        """))
    }

    func testWithoutDiagnosticsNoDiagnosticsSectionIsWritten() {
        let unchanged = preview
        let explicit = FlowConflictPreview(
            base: unchanged.base,
            left: unchanged.left,
            right: unchanged.right,
            findings: unchanged.findings,
            omittedCount: unchanged.omittedCount,
            diagnostics: []
        )

        XCTAssertNil(explicit.diagnostics)
        for output in [ConflictPreviewRenderer().text(explicit), ConflictPreviewRenderer().markdown(explicit)] {
            XCTAssertFalse(output.contains("Diagnostics"), output)
        }
        XCTAssertEqual(ConflictPreviewRenderer().text(explicit), ConflictPreviewRenderer().text(unchanged))
        XCTAssertEqual(ConflictPreviewRenderer().markdown(explicit), ConflictPreviewRenderer().markdown(unchanged))
    }

    func testDiagnosticsCloseTheTextAndMarkdownAfterTheFindings() {
        let findings = preview
        let function = location("Sources/App.swift", line: 4, "run()").range
        let failed = FlowConflictPreview(
            base: findings.base,
            left: findings.left,
            right: findings.right,
            findings: findings.findings,
            omittedCount: findings.omittedCount,
            diagnostics: [
                AnalysisDiagnostic(
                    severity: .error,
                    code: .resourceLimit,
                    message: "Right branch: Could not analyze Sources/Big_File.swift: nodeLimitExceeded(limit: 9).",
                    path: "Sources/Big_File.swift"
                ),
                AnalysisDiagnostic(
                    severity: .error,
                    code: .internalInvariant,
                    message: "Left branch: Could not build the flow of `run()`: \u{1B}stop.",
                    path: "Sources/App.swift",
                    range: function
                )
            ]
        )
        // Only the file that could not be analyzed makes its overlap unknown, not the function whose flow failed.
        let summary = "they do not predict the merge."
        let unknown = { (path: String) in
            " Could not analyze \(path), so whether both branches change the same code there is unknown."
        }
        let text = ConflictPreviewRenderer().text(findings)
            .replacingOccurrences(of: summary, with: summary + unknown("Sources/Big_File.swift"))
        let markdown = ConflictPreviewRenderer().markdown(findings)
            .replacingOccurrences(of: summary, with: summary + unknown("`Sources/Big_File.swift`"))

        XCTAssertEqual(ConflictPreviewRenderer().text(failed), text + """

        Diagnostics:
          Left branch: Could not build the flow of `run()`: \\u{1B}stop.
          Right branch: Could not analyze Sources/Big_File.swift: nodeLimitExceeded(limit: 9).

        """)
        XCTAssertEqual(ConflictPreviewRenderer().markdown(failed), markdown + """

        ### Diagnostics

        - Left branch: Could not build the flow of \\`run()\\`: \\\\u{1B}stop.
        - Right branch: Could not analyze Sources/Big\\_File.swift: nodeLimitExceeded(limit: 9).

        """)
    }

    func testTextEscapesControlCharactersAndMarkdownFencesBackticks() {
        let finding = FlowConflictFinding(
            id: StableID(rawValue: "f1"),
            kind: .sameStatement,
            confidence: .high,
            path: "Sources/\u{1B}[31mEvil.swift",
            functionName: "run()",
            left: location("Sources/\u{1B}[31mEvil.swift", line: nil, "print(`x`)\u{07}"),
            right: location("Sources/\u{1B}[31mEvil.swift", line: 3, "print(1)"),
            prompt: "Both branches change `print`. Check the combined result."
        )
        let preview = FlowConflictPreview(
            base: RevisionIdentity("base\u{1B}"),
            left: RevisionIdentity("left"),
            right: RevisionIdentity("right"),
            findings: [finding]
        )

        let text = ConflictPreviewRenderer().text(preview)
        XCTAssertFalse(text.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x07 }, text)
        XCTAssertTrue(text.contains("Sources/\\u{1B}[31mEvil.swift"), text)
        XCTAssertTrue(text.contains("left:  modified at Sources/\\u{1B}[31mEvil.swift  print(`x`)\\u{7}"), text)

        let markdown = ConflictPreviewRenderer().markdown(preview)
        XCTAssertFalse(markdown.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x07 }, markdown)
        XCTAssertTrue(markdown.contains("``print(`x`)\\u{7}``"), markdown)
        XCTAssertTrue(markdown.contains("### `Sources/\\u{1B}[31mEvil.swift`"), markdown)
        XCTAssertTrue(markdown.contains("Base `base\\u{1B}`"), markdown)
    }

    /// The findings in the files at two spellings of one path, whose accent is composed two ways, go under a heading
    /// each, and the summary names each of those files whose analysis failed.
    func testTheFilesAtTwoSpellingsOfAPathGetAHeadingEach() {
        let decomposed = "\(PathSpellings.decomposed)/a.go"
        let precomposed = "\(PathSpellings.precomposed)/a.go"
        func finding(_ id: String, _ path: String, _ function: String) -> FlowConflictFinding {
            FlowConflictFinding(
                id: StableID(rawValue: id),
                kind: .sameStatement,
                confidence: .high,
                path: path,
                functionName: function,
                left: location(path, line: 2, "first()"),
                right: location(path, line: 2, "second()"),
                prompt: "Both branches change one statement."
            )
        }
        let twins = FlowConflictPreview(
            base: RevisionIdentity("base"),
            left: RevisionIdentity("left"),
            right: RevisionIdentity("right"),
            findings: [finding("f1", decomposed, "A()"), finding("f2", precomposed, "B()")],
            diagnostics: [decomposed, precomposed].map { path in
                AnalysisDiagnostic(severity: .error, code: .resourceLimit, message: "Could not analyze it.", path: path)
            }
        )

        let text = PathSpellings.spelled(ConflictPreviewRenderer().text(twins))

        XCTAssertTrue(text.contains(#" Could not analyze cafe\u{301}/a.go, caf\u{e9}/a.go, so "#), text)
        XCTAssertTrue(text.contains(#"""

        cafe\u{301}/a.go
          A()
            [same statement, high] Both branches change one statement.
              left:  modified at cafe\u{301}/a.go:3  first()
              right: modified at cafe\u{301}/a.go:3  second()

        caf\u{e9}/a.go
          B()
            [same statement, high] Both branches change one statement.
              left:  modified at caf\u{e9}/a.go:3  first()
              right: modified at caf\u{e9}/a.go:3  second()

        """#), text)
    }

    func testFindingsOutsideFunctionsComeLastInTheirFile() throws {
        let outside = FlowConflictFinding(
            id: StableID(rawValue: "f1"),
            kind: .textualOverlap,
            confidence: .medium,
            path: Self.cart,
            left: location(Self.cart, line: 40, "rate"),
            right: location(Self.cart, line: 40, "rate"),
            prompt: "Both branches edit line 41 of `Sources/Cart.swift`. Check how the edits combine."
        )
        let inside = FlowConflictFinding(
            id: StableID(rawValue: "f2"),
            kind: .textualOverlap,
            confidence: .low,
            path: Self.cart,
            functionName: "Cart.shippingTotal(items:)",
            left: location(Self.cart, line: 5, "total += price", .added),
            right: location(Self.cart, line: 5, "total += price"),
            prompt: "Both branches edit line 6 of `Sources/Cart.swift`. Check how the edits combine."
        )
        let preview = FlowConflictPreview(
            base: RevisionIdentity("b"),
            left: RevisionIdentity("l"),
            right: RevisionIdentity("r"),
            findings: [outside, inside]
        )
        XCTAssertEqual(
            preview.findings.map(\.id),
            [outside.id, inside.id],
            "The outside finding ranks first by its confidence."
        )

        let text = ConflictPreviewRenderer().text(preview)
        XCTAssertLessThan(
            try XCTUnwrap(text.range(of: "  Cart.shippingTotal(items:)")).lowerBound,
            try XCTUnwrap(text.range(of: "  (outside functions)")).lowerBound,
            text
        )
        let markdown = ConflictPreviewRenderer().markdown(preview)
        XCTAssertLessThan(
            try XCTUnwrap(markdown.range(of: "#### `Cart.shippingTotal(items:)`")).lowerBound,
            try XCTUnwrap(markdown.range(of: "#### Outside functions")).lowerBound,
            markdown
        )
    }

    func testLongLabelsAreCutInText() {
        let label = "let total = " + String(repeating: "x + ", count: 40) + "1"
        let finding = FlowConflictFinding(
            id: StableID(rawValue: "f1"),
            kind: .sameStatement,
            confidence: .high,
            path: Self.cart,
            left: location(Self.cart, line: 1, label),
            right: location(Self.cart, line: 1, "x"),
            prompt: "Both branches change `x`. Check the combined result."
        )
        let text = ConflictPreviewRenderer().text(FlowConflictPreview(
            base: RevisionIdentity("b"),
            left: RevisionIdentity("l"),
            right: RevisionIdentity("r"),
            findings: [finding]
        ))

        XCTAssertFalse(text.contains(label))
        XCTAssertTrue(text.contains("…"), text)
    }

    func testJSONRoundTripsAndEndsInANewline() throws {
        let json = try ConflictPreviewRenderer().json(preview)

        XCTAssertTrue(json.hasSuffix("}\n"))
        XCTAssertTrue(json.contains("\"schemaVersion\" : 1"), json)
        XCTAssertTrue(json.contains("\"path\" : \"Sources/Cart.swift\""), "Slashes are not escaped.")
        XCTAssertEqual(try JSONDecoder().decode(FlowConflictPreview.self, from: Data(json.utf8)), preview)
    }

    func testOutputGivesNoMergeVerdicts() {
        let outputs = [ConflictPreviewRenderer().text(preview), ConflictPreviewRenderer().markdown(preview)]
        for output in outputs {
            let words = output.lowercased().split { !$0.isLetter }.map(String.init)
            for verdict in ["conflict", "conflicts", "breaks", "safe", "will"] {
                XCTAssertFalse(words.contains(verdict), "The output says \"\(verdict)\".")
            }
        }
    }
}
