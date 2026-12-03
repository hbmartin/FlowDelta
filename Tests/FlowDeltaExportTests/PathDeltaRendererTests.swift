import FlowDeltaCore
@testable import FlowDeltaExport
import XCTest

/// Path changes as plain text, Markdown and JSON.
final class PathDeltaRendererTests: XCTestCase {
    private static func id(_ name: String) -> StableID {
        StableID(rawValue: "d.\(name)")
    }

    private static func step(
        _ name: String,
        _ label: String,
        _ state: DeltaState = .retained,
        _ presence: FlowPathPresence = .both
    ) -> FlowPathStep {
        FlowPathStep(nodeID: id(name), label: label, state: state, presence: presence)
    }

    private static func decision(_ name: String, _ kind: FlowEdgeKind, _ label: String?) -> FlowPathDecision {
        FlowPathDecision(nodeID: id(name), branch: FlowPathBranch(kind: kind, label: label))
    }

    private static func change(
        _ kind: FlowPathChangeKind,
        decisions: [FlowPathDecision],
        steps: [FlowPathStep],
        terminal: FlowPathTerminal,
        oldTerminal: FlowPathTerminal? = nil,
        start: String = "entry"
    ) -> FlowPathChange {
        FlowPathChange(
            id: StableID(rawValue: "path.\(kind.rawValue).\(steps.count)"),
            kind: kind,
            signature: FlowPathSignature(start: id(start), decisions: decisions, startsAtEntry: start == "entry"),
            steps: steps,
            terminal: terminal,
            oldTerminal: oldTerminal
        )
    }

    private static let shipping = FlowPathDelta(
        id: StableID(rawValue: "function.shipping"),
        displayName: "shippingTotal(_:)",
        path: "Sources/Checkout/Shipping.swift",
        paths: [
            change(
                .added,
                decisions: [decision("g", .conditionFalse, "else")],
                steps: [
                    step("entry", "Entry"),
                    step("g", "guard !items.isEmpty", .added, .new),
                    step("r0", "return 0", .added, .new),
                    step("exit", "Exit")
                ],
                terminal: FlowPathTerminal(kind: .exit, lastStatementID: id("r0"))
            ),
            change(
                .removed,
                decisions: [decision("c", .conditionTrue, "true")],
                steps: [step("entry", "Entry"), step("c", "if cached", .removed), step("r1", "return cache")],
                terminal: FlowPathTerminal(kind: .exit, lastStatementID: id("r1"))
            ),
            change(
                .retargeted,
                decisions: [decision("v", .conditionFalse, "else")],
                steps: [
                    step("entry", "Entry"),
                    step("v", "guard isValid"),
                    step("r9", "return -1", .removed, .old),
                    step("t", "throw Failure()", .added, .new)
                ],
                terminal: FlowPathTerminal(kind: .errorExit, lastStatementID: id("t")),
                oldTerminal: FlowPathTerminal(kind: .exit, lastStatementID: id("r9"))
            ),
            change(
                .modified,
                decisions: [decision("h", .conditionTrue, "next")],
                steps: [step("h", "for item in items"), step("b", "total += item.price", .modified)],
                terminal: FlowPathTerminal(
                    kind: .loopBack,
                    headerID: id("h"),
                    headerLabel: "for item in items",
                    lastStatementID: id("b")
                ),
                start: "h"
            )
        ],
        pathCounts: FlowPathCounts(old: 3, new: 4),
        truncated: true,
        diagnostics: [FlowPathDiagnostic(
            code: .resourceLimit,
            message: "shippingTotal(_:) lists the first 4 of 5 changed paths."
        )]
    )

    private static func quiet(_ name: String) -> FlowPathDelta {
        FlowPathDelta(
            id: StableID(rawValue: "function.\(name)"),
            displayName: "\(name)(_:)",
            path: "Sources/Checkout/Shipping.swift",
            paths: [],
            pathCounts: FlowPathCounts(old: 2, new: 2)
        )
    }

    private static let report = FlowPathDeltaReport(
        base: RevisionIdentity("base"),
        target: RevisionIdentity("head"),
        functions: [quiet("legacyDiscount"), shipping, quiet("auditOrder")]
    )

    func testTextListsChangedPathsWithKindMarkers() {
        XCTAssertEqual(PathDeltaRenderer().text(Self.report), """
        Path changes for base..head
        Paths come from the code's syntax alone, so some may be infeasible at run time.

        shippingTotal(_:) in Sources/Checkout/Shipping.swift
          Paths: 3 old, 4 new. Changed: 1 added, 1 removed, 1 retargeted, 1 modified.
          + `guard !items.isEmpty` else → `return 0`
          − `if cached` true → `return cache`
          ~ `guard isValid` else → `throw Failure()` → error exit (was `return -1`)
          ± from `for item in items`: next → `total += item.price` → back to `for item in items`
          Note: shippingTotal(_:) lists the first 4 of 5 changed paths.

        2 other functions have no changed paths.

        """)
    }

    func testMarkdownNamesKindsInWords() {
        XCTAssertEqual(PathDeltaRenderer().markdown(Self.report), """
        ## Path changes

        Revisions `base..head`. Paths come from the code's syntax alone, so some may be infeasible at run time.

        ### `shippingTotal(_:)` in `Sources/Checkout/Shipping.swift`

        Paths: 3 old, 4 new. Changed: 1 added, 1 removed, 1 retargeted, 1 modified.

        - **Added:** `guard !items.isEmpty` else → `return 0`
        - **Removed:** `if cached` true → `return cache`
        - **Retargeted:** `guard isValid` else → `throw Failure()` → error exit (was `return -1`)
        - **Modified:** from `for item in items`: next → `total += item.price` → back to `for item in items`

        > **Note:** shippingTotal(\\_:) lists the first 4 of 5 changed paths.

        2 other functions have no changed paths.

        """)
    }

    func testJSONIsSortedPrettyAndRoundTrips() throws {
        let json = try PathDeltaRenderer().json(Self.report)

        XCTAssertTrue(json.hasSuffix("}\n"))
        XCTAssertTrue(json.contains("\"schemaVersion\" : 1"))
        XCTAssertTrue(json.contains(FlowPathDeltaReport.feasibilityNote))
        let decoded = try JSONDecoder().decode(FlowPathDeltaReport.self, from: Data(json.utf8))
        XCTAssertEqual(decoded, Self.report)
        XCTAssertEqual(try PathDeltaRenderer().json(decoded), json)
    }

    func testOutputsSayOnceThatPathsMayBeInfeasible() throws {
        let renderer = PathDeltaRenderer()
        for output in try [renderer.text(Self.report), renderer.markdown(Self.report), renderer.json(Self.report)] {
            XCTAssertEqual(output.components(separatedBy: "infeasible").count - 1, 1, output)
        }
    }

    func testReportWithoutChangesSaysSo() {
        let report = FlowPathDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("head"),
            functions: [Self.quiet("auditOrder")]
        )

        XCTAssertEqual(PathDeltaRenderer().text(report), """
        Path changes for base..head
        Paths come from the code's syntax alone, so some may be infeasible at run time.

        No function has changed paths.

        """)
        XCTAssertTrue(PathDeltaRenderer().markdown(report).hasSuffix("\n\nNo function has changed paths.\n"))
    }

    func testTerminalsWithoutAStatementAndUnusualBranches() {
        let function = FlowPathDelta(
            id: StableID(rawValue: "function.load"),
            displayName: "load()",
            path: "Load.swift",
            paths: [
                Self.change(
                    .added,
                    decisions: [Self.decision("t", .throwFlow, nil)],
                    steps: [Self.step("entry", "Entry"), Self.step("t", "let data = try read()", .added, .new)],
                    terminal: FlowPathTerminal(kind: .errorExit, lastStatementID: Self.id("t"))
                ),
                Self.change(
                    .added,
                    decisions: [Self.decision("s", .switchCase, "case .empty:")],
                    steps: [Self.step("entry", "Entry"), Self.step("s", "switch state", .added, .new)],
                    terminal: FlowPathTerminal(kind: .exit, lastStatementID: Self.id("s"))
                ),
                Self.change(
                    .added,
                    decisions: [],
                    steps: [Self.step("entry", "Entry"), Self.step("x", "spin()", .added, .new)],
                    terminal: FlowPathTerminal(kind: .deadEnd, lastStatementID: Self.id("x"))
                )
            ],
            pathCounts: FlowPathCounts(old: nil, new: Int.max)
        )
        let text = PathDeltaRenderer().text(FlowPathDeltaReport(
            base: RevisionIdentity("a"),
            target: RevisionIdentity("b"),
            functions: [function]
        ))

        XCTAssertTrue(text.contains("  Paths: 9223372036854775807 or more new. Changed: 3 added.\n"), text)
        XCTAssertTrue(text.contains("  + `let data = try read()` throws → error exit\n"), text)
        XCTAssertTrue(text.contains("  + `switch state` `case .empty:` → exit\n"), text)
        XCTAssertTrue(text.contains("  + `spin()` → stops\n"), text)
        XCTAssertFalse(text.contains("other function"), "Every function is listed")
    }

    func testFunctionsAreListedByPathThenName() {
        func function(_ name: String, path: String, id: String) -> FlowPathDelta {
            FlowPathDelta(
                id: StableID(rawValue: id),
                displayName: name,
                path: path,
                paths: [Self.change(
                    .added,
                    decisions: [],
                    steps: [Self.step("x", "work()", .added, .new)],
                    terminal: FlowPathTerminal(kind: .exit, lastStatementID: Self.id("x"))
                )],
                pathCounts: FlowPathCounts(old: nil, new: 1)
            )
        }
        let report = FlowPathDeltaReport(base: RevisionIdentity("a"), target: RevisionIdentity("b"), functions: [
            function("zeta()", path: "A.swift", id: "1"),
            function("beta()", path: "B.swift", id: "0"),
            function("alpha()", path: "A.swift", id: "2")
        ])

        let headers = PathDeltaRenderer().text(report).split(separator: "\n").filter { $0.hasSuffix(".swift") }

        XCTAssertEqual(headers, ["alpha() in A.swift", "zeta() in A.swift", "beta() in B.swift"])
    }

    func testLabelsAreEscapedAndShortened() throws {
        let tricky = "print(\"\u{1B}[31m\")\n    .flush() // `ticks` " + String(repeating: "x", count: 80)
        let function = FlowPathDelta(
            id: StableID(rawValue: "function.log"),
            displayName: "log\u{7}()",
            path: "Log.swift",
            paths: [Self.change(
                .modified,
                decisions: [],
                steps: [Self.step("entry", "Entry"), Self.step("p", tricky, .modified)],
                terminal: FlowPathTerminal(kind: .exit, lastStatementID: Self.id("p"))
            )],
            pathCounts: FlowPathCounts(old: 1, new: 1)
        )
        let report = FlowPathDeltaReport(
            base: RevisionIdentity("a"),
            target: RevisionIdentity("b"),
            functions: [function]
        )

        let text = PathDeltaRenderer().text(report)
        XCTAssertFalse(text.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{7}" })
        XCTAssertTrue(text.contains("log\\u{7}() in Log.swift"), text)
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0.hasPrefix("  ± ") })
        XCTAssertTrue(line.hasPrefix("  ± ``print(\"\\u{1B}[31m\") .flush() // `ticks` x"), String(line))
        XCTAssertTrue(line.hasSuffix("…``"), String(line))

        let markdown = PathDeltaRenderer().markdown(report)
        XCTAssertTrue(markdown.contains("- **Modified:** ``print(\""), markdown)
        XCTAssertFalse(markdown.contains("\n    .flush()"), "Labels stay on one line")
    }

    func testRevisionsNamesAndPathsAreWholeWhileBranchLabelsAreShortened() throws {
        let base = String(repeating: "0a1b2c3d", count: 5)
        let target = String(repeating: "4e5f6a7b", count: 5)
        let path = "Sources/Checkout/Shipping/Estimates/International/CustomsDutyEstimator.swift"
        let name = "estimateCustomsDuty(for:destination:declaredValue:currency:)"
        let handler = "catch let error as\n    ShippingError where error.isRecoverable && "
            + String(repeating: "y", count: 40)
        let function = FlowPathDelta(
            id: StableID(rawValue: "function.estimate"),
            displayName: name,
            path: path,
            paths: [Self.change(
                .added,
                decisions: [Self.decision("d", .catchFlow, handler)],
                steps: [
                    Self.step("entry", "Entry"),
                    Self.step("d", "try estimate()", .modified),
                    Self.step("h", "recover()", .added, .new)
                ],
                terminal: FlowPathTerminal(kind: .exit, lastStatementID: Self.id("h"))
            )],
            pathCounts: FlowPathCounts(old: 1, new: 2)
        )
        let report = FlowPathDeltaReport(
            base: RevisionIdentity(base),
            target: RevisionIdentity(target),
            functions: [function]
        )

        let markdown = PathDeltaRenderer().markdown(report)
        XCTAssertTrue(markdown.contains("Revisions `\(base)..\(target)`. "), markdown)
        XCTAssertTrue(markdown.contains("\n### `\(name)` in `\(path)`\n"), markdown)

        let text = PathDeltaRenderer().text(report)
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0.hasPrefix("  + ") })
        let shortened = "catch let error as ShippingError where error.isRecoverable"
        XCTAssertTrue(line.hasPrefix("  + `try estimate()` \(shortened)"), String(line))
        XCTAssertTrue(line.hasSuffix("… → `recover()`"), String(line))
        XCTAssertFalse(line.contains("yyy"), String(line))
        let item = try XCTUnwrap(markdown.split(separator: "\n").first { $0.hasPrefix("- **Added:**") })
        XCTAssertTrue(item.hasPrefix("- **Added:** `try estimate()` \(shortened)"), String(item))
        XCTAssertFalse(item.contains("yyy"), String(item))
    }

    func testSummaryCountsChangesTheLimitLeftOut() {
        let listed = (0 ..< 2).map { index in
            Self.change(
                .added,
                decisions: [Self.decision("s", .switchCase, "case \(index)")],
                steps: [Self.step("entry", "Entry"), Self.step("s", "switch value", .modified)],
                terminal: FlowPathTerminal(kind: .exit, lastStatementID: Self.id("s"))
            )
        }
        let function = FlowPathDelta(
            id: StableID(rawValue: "function.route"),
            displayName: "route()",
            path: "Route.swift",
            paths: listed,
            pathCounts: FlowPathCounts(old: 120, new: 200),
            changeCounts: FlowPathChangeCounts(added: 100, removed: 0, retargeted: 0, modified: 20),
            truncated: true
        )
        let report = FlowPathDeltaReport(
            base: RevisionIdentity("a"),
            target: RevisionIdentity("b"),
            functions: [function]
        )

        let summary = "Paths: 120 old, 200 new. Changed, 2 of 120 shown: 100 added, 20 modified."
        XCTAssertTrue(PathDeltaRenderer().text(report).contains("\n  \(summary)\n"))
        XCTAssertTrue(PathDeltaRenderer().markdown(report).contains("\n\(summary)\n"))
    }

    /// The review's Paths pop-up writes routes with FlowDeltaCore's route text; each path line of the text is that
    /// route after its marker, byte for byte.
    func testPathLinesAreTheCoreRouteTheReviewShows() {
        let lines = PathDeltaRenderer().text(Self.report).split(separator: "\n").map(String.init)
        for change in Self.shipping.paths {
            let line = "  \(FlowPathRouteText.marker(for: change.kind)) \(FlowPathRouteText.route(of: change))"
            XCTAssertTrue(lines.contains(line), line)
        }
        let retargeted = Self.shipping.paths[2]
        XCTAssertTrue(PathDeltaRenderer().markdown(Self.report).contains(
            "- **Retargeted:** \(FlowPathRouteText.route(of: retargeted))\n"
        ))
        XCTAssertEqual(
            FlowPathRouteText.route(of: retargeted, branchText: { "<\($0)>" }),
            "`guard isValid` <else> → `throw Failure()` → error exit (was `return -1`)"
        )
    }
}
