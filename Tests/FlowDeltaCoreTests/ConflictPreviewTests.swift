import FlowDeltaCore
import Foundation
import XCTest

/// Ranking, limits, input checks, determinism and wording of conflict previews.
final class ConflictPreviewTests: XCTestCase {
    private typealias Fixture = ConflictFixture
    private let function = Fixture.shippingTotal

    private func reports(
        _ left: Fixture.Edit,
        _ right: Fixture.Edit
    ) -> (left: RevisionFlowDeltaReport, right: RevisionFlowDeltaReport) {
        (
            Fixture.report("left", functions: [Fixture.delta(function, branch: "left", left)]),
            Fixture.report("right", functions: [Fixture.delta(function, branch: "right", right)])
        )
    }

    private var overlappingEdits: (left: RevisionFlowDeltaReport, right: RevisionFlowDeltaReport) {
        reports(
            Fixture.Edit(modified: ["s3": "let price = item.cost", "s5": "total += price * 2"]),
            Fixture.Edit(modified: ["s5": "total += price + tax", "s7": "return total * 2"])
        )
    }

    func testFindingsRankBySeverityThenConfidence() throws {
        let edits = overlappingEdits
        let result = try FlowConflictPreview.make(left: edits.left, right: edits.right)

        XCTAssertEqual(result.findings.map(\.kind), [.sameStatement, .dataConfluence, .dataConfluence, .dataConfluence])
        XCTAssertEqual(result.findings.map(\.confidence), [.high, .high, .high, .medium])
        XCTAssertEqual(result.omittedCount, 0)
        for (earlier, later) in zip(result.findings, result.findings.dropFirst()) {
            XCTAssertTrue(earlier.ranks(before: later), "\(earlier.id) should rank before \(later.id)")
        }
        XCTAssertEqual(Set(result.findings.map(\.id)).count, result.findings.count)
        XCTAssertEqual(result.base, RevisionIdentity("base"))
        XCTAssertEqual(result.left, RevisionIdentity("left"))
        XCTAssertEqual(result.right, RevisionIdentity("right"))
        XCTAssertEqual(result.schemaVersion, FlowConflictPreview.currentSchemaVersion)
    }

    func testTheLimitKeepsTheHighestRankedFindingsAndCountsTheRest() throws {
        let edits = overlappingEdits
        let all = try FlowConflictPreview.make(left: edits.left, right: edits.right)
        let capped = try FlowConflictPreview.make(
            left: edits.left,
            right: edits.right,
            options: FlowConflictOptions(maxFindings: 2)
        )

        XCTAssertEqual(capped.findings, Array(all.findings.prefix(2)))
        XCTAssertEqual(capped.omittedCount, 2)
    }

    func testDecodedOptionsAreClampedLikeConstructedOnes() throws {
        let decoded = try JSONDecoder().decode(
            FlowConflictOptions.self,
            from: Data(#"{"maxFindings": -3, "maxDataHops": 0}"#.utf8)
        )
        XCTAssertEqual(decoded, FlowConflictOptions(maxFindings: 0, maxDataHops: 1))
        XCTAssertEqual(
            try JSONDecoder().decode(FlowConflictOptions.self, from: Data("{}".utf8)),
            FlowConflictOptions(),
            "Missing limits take their defaults."
        )

        let edits = overlappingEdits
        let preview = try FlowConflictPreview.make(left: edits.left, right: edits.right, options: decoded)
        XCTAssertEqual(preview.findings, [])
        XCTAssertEqual(preview.omittedCount, 3, "One def-use hop leaves out the two-hop data confluence.")

        var mutated = FlowConflictOptions()
        mutated.maxFindings = -1
        let mutatedPreview = try FlowConflictPreview.make(left: edits.left, right: edits.right, options: mutated)
        XCTAssertEqual(mutatedPreview.findings, [], "A limit set after construction is clamped where it is used.")

        var noHops = FlowConflictOptions()
        noHops.maxDataHops = 0
        XCTAssertEqual(
            try FlowConflictPreview.make(left: edits.left, right: edits.right, options: noHops),
            try FlowConflictPreview.make(left: edits.left, right: edits.right, options: .init(maxDataHops: 1)),
            "A hop limit set after construction is clamped where it is used."
        )
    }

    func testFindingsOutsideFunctionsRankLastAmongEqualFindings() {
        func finding(_ id: String, functionName: String?) -> FlowConflictFinding {
            let location = FlowConflictLocation(path: Fixture.cartPath, range: nil, label: "x", state: .modified)
            return FlowConflictFinding(
                id: StableID(rawValue: id),
                kind: .textualOverlap,
                confidence: .medium,
                path: Fixture.cartPath,
                functionName: functionName,
                left: location,
                right: location,
                prompt: "Both branches edit line 1 of `Sources/Cart.swift`. Check how the edits combine."
            )
        }
        let unnamed = finding("a", functionName: nil)
        let empty = finding("b", functionName: "")
        let named = finding("c", functionName: "Cart.shippingTotal(items:)")

        XCTAssertTrue(empty.ranks(before: unnamed), "Findings without a function name rank last, as text lists them.")
        XCTAssertFalse(unnamed.ranks(before: empty), "The order is strict.")
        XCTAssertTrue(named.ranks(before: unnamed))
        XCTAssertFalse(unnamed.ranks(before: named))
    }

    func testReportsWithDifferentBasesAreRejected() {
        let left = Fixture.report("left", base: "main", functions: [])
        let right = Fixture.report("right", base: "release", functions: [])

        XCTAssertThrowsError(try FlowConflictPreview.make(left: left, right: right)) { error in
            XCTAssertEqual(
                error as? FlowConflictPreviewError,
                .baseMismatch(left: RevisionIdentity("main"), right: RevisionIdentity("release"))
            )
            XCTAssertTrue(String(describing: error).contains("merge base"))
        }
    }

    func testEachBranchsAnalysisErrorsAreKeptOnceAndLabeled() throws {
        let edits = overlappingEdits
        let error = AnalysisDiagnostic(
            severity: .error,
            code: .resourceLimit,
            message: "Could not analyze Big.swift: too big.",
            path: "Big.swift"
        )
        let warning = AnalysisDiagnostic(severity: .warning, code: .partialParse, message: "Parsed.", path: "Big.swift")
        let broken = FileFlowDelta(
            comparison: FileComparison(
                old: nil,
                new: SourceSnapshot(path: "Big.swift", revision: edits.right.target, language: .swift, text: "x\n")
            ),
            entityChanges: [],
            functionDeltas: [],
            diagnostics: [error, warning]
        )
        // An analysis lists a file's errors on the file and again on the report.
        let right = RevisionFlowDeltaReport(
            base: edits.right.base,
            target: edits.right.target,
            files: edits.right.files + [broken],
            diagnostics: [error]
        )

        let preview = try FlowConflictPreview.make(left: edits.left, right: right)
        let healthy = try FlowConflictPreview.make(left: edits.left, right: edits.right)

        // The file that could not be analyzed also gets a warning that its overlap is unknown.
        XCTAssertEqual(preview.diagnostics?.map(\.message), [
            "Right branch: Could not analyze Big.swift: too big.",
            "Unknown overlap in Big.swift: it could not be analyzed on the right branch, so the preview cannot tell "
                + "where both branches change it."
        ])
        XCTAssertEqual(preview.diagnostics?.map(\.severity), [.error, .warning])
        XCTAssertEqual(preview.diagnostics?.map(\.code), [.resourceLimit, .resourceLimit])
        XCTAssertEqual(preview.diagnostics?.map(\.path), ["Big.swift", "Big.swift"])
        XCTAssertEqual(preview.findings, healthy.findings)
        XCTAssertNil(healthy.diagnostics)
        XCTAssertEqual(try JSONDecoder().decode(FlowConflictPreview.self, from: JSONEncoder().encode(preview)), preview)
    }

    func testErrorsWithTheSameMessageAtDifferentPlacesAreAllKept() throws {
        let edits = overlappingEdits
        func error(_ path: String, line: Int, code: DiagnosticCode = .resourceLimit) -> AnalysisDiagnostic {
            let start = SourceLocation(utf8Offset: line * 10, utf16Offset: line * 10, line: line, utf16Column: 0)
            let end = SourceLocation(utf8Offset: line * 10 + 5, utf16Offset: line * 10 + 5, line: line, utf16Column: 5)
            return AnalysisDiagnostic(
                severity: .error,
                code: code,
                message: "Could not build a flow.",
                path: path,
                range: SourceRange(start: start, end: end)
            )
        }
        let file = { (path: String, diagnostics: [AnalysisDiagnostic]) in
            FileFlowDelta(
                comparison: FileComparison(
                    old: nil,
                    new: SourceSnapshot(path: path, revision: edits.right.target, language: .swift, text: "x\n")
                ),
                entityChanges: [],
                functionDeltas: [],
                diagnostics: diagnostics
            )
        }
        let errors = [
            error("A.swift", line: 1), error("A.swift", line: 1, code: .internalInvariant),
            error("A.swift", line: 7), error("B.swift", line: 1)
        ]
        let right = RevisionFlowDeltaReport(
            base: edits.right.base,
            target: edits.right.target,
            files: edits.right.files + [file("A.swift", Array(errors.prefix(3))), file("B.swift", [errors[3]])],
            diagnostics: errors
        )

        let preview = try FlowConflictPreview.make(left: edits.left, right: right)

        XCTAssertEqual(preview.diagnostics?.map(\.path), ["A.swift", "A.swift", "A.swift", "B.swift"])
        let samePlace = preview.diagnostics?.filter { $0.path == "A.swift" && $0.range?.start.line == 1 }
        XCTAssertEqual(Set(samePlace?.map(\.code) ?? []), [.resourceLimit, .internalInvariant])
        XCTAssertEqual(Set(preview.diagnostics?.compactMap(\.range?.start.line) ?? []), [1, 7])
        XCTAssertEqual(Set(preview.diagnostics?.map(\.message) ?? []), ["Right branch: Could not build a flow."])
    }

    func testThePreviousInitializerStillMakesAPreviewWithoutDiagnostics() {
        let make: (RevisionIdentity, RevisionIdentity, RevisionIdentity, [FlowConflictFinding], Int)
            -> FlowConflictPreview = FlowConflictPreview.init(base:left:right:findings:omittedCount:)
        let preview = make(RevisionIdentity("base"), RevisionIdentity("left"), RevisionIdentity("right"), [], 3)

        XCTAssertEqual(preview.omittedCount, 3)
        XCTAssertNil(preview.diagnostics)
        XCTAssertEqual(
            FlowConflictPreview(
                base: RevisionIdentity("base"),
                left: RevisionIdentity("left"),
                right: RevisionIdentity("right"),
                findings: []
            ).omittedCount,
            0
        )
    }

    func testEditsInDifferentFunctionsProduceNothing() throws {
        let other = Fixture.straight("audit", path: "Sources/Audit.swift", statements: ["log(total)", "flush()"])
        let result = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [
                Fixture.delta(function, branch: "left", Fixture.Edit(modified: ["s5": "total += price * 2"]))
            ]),
            right: Fixture.report("right", functions: [
                Fixture.delta(other, branch: "right", Fixture.Edit(modified: ["s2": "flush(now: true)"]))
            ])
        )

        XCTAssertEqual(result.findings, [])
        XCTAssertEqual(result.omittedCount, 0)
    }

    func testThePreviewDoesNotDependOnInputOrder() throws {
        var generator = ConflictShuffleGenerator(seed: 7)
        let scenario = Scenario()
        let expected = try FlowConflictPreview.make(left: scenario.left(), right: scenario.right())
        XCTAssertGreaterThan(expected.findings.count, 4)
        for _ in 0 ..< 5 {
            let shuffled = try FlowConflictPreview.make(
                left: scenario.left(shuffledWith: &generator),
                right: scenario.right(shuffledWith: &generator)
            )
            XCTAssertEqual(shuffled, expected)
        }
    }

    func testPromptsStayReviewPromptsRatherThanVerdicts() throws {
        let scenario = Scenario()
        var prompts = try FlowConflictPreview.make(left: scenario.left(), right: scenario.right()).findings
            .map(\.prompt)
        prompts += try FlowConflictPreview.make(left: scenario.right(), right: scenario.left()).findings.map(\.prompt)
        let removals = reports(
            Fixture.Edit(removed: ["s3", "s4"], added: [Fixture.Addition(id: "a1", label: "log()", before: "s7")]),
            Fixture.Edit(
                modified: ["s4": "if price > 0"],
                removed: ["s5"],
                added: [Fixture.Addition(id: "b1", label: "audit()", before: "s7")]
            )
        )
        prompts += try FlowConflictPreview.make(left: removals.left, right: removals.right).findings.map(\.prompt)
        prompts += try FlowConflictPreview.make(left: removals.right, right: removals.left).findings.map(\.prompt)

        XCTAssertGreaterThan(prompts.count, 10)
        let verdicts = ["conflict", "conflicts", "breaks", "break", "safe", "safely", "will"]
        for prompt in prompts {
            let words = prompt.lowercased().split { !$0.isLetter }.map(String.init)
            for verdict in verdicts {
                XCTAssertFalse(words.contains(verdict), "\"\(prompt)\" says \"\(verdict)\".")
            }
            XCTAssertTrue(prompt.hasSuffix("."), prompt)
            XCTAssertTrue(prompt.contains("`"), "\"\(prompt)\" names no code.")
        }
    }

    func testALargeFunctionPreviewsQuickly() throws {
        let count = 2000
        let statements = (1 ... count).map {
            Fixture.Statement(id: "s\($0)", label: "v\($0) = v\($0 - 1) + 1", lines: $0 ... $0)
        }
        let chain = ["entry"] + statements.map(\.id) + ["exit"]
        let long = Fixture.Function(
            name: "long",
            qualifiedName: "long()",
            lines: 0 ... (count + 1),
            statements: statements,
            edges: zip(chain, chain.dropFirst()).map { Fixture.Edge(source: $0, target: $1) },
            data: (1 ..< count).map { Fixture.Use(symbol: "v\($0)", definition: "s\($0)", use: "s\($0 + 1)") }
        )
        func edit(from first: Int) -> Fixture.Edit {
            Fixture.Edit(modified: Dictionary(uniqueKeysWithValues: stride(from: first, through: count, by: 2).map {
                ("s\($0)", "v\($0) = 0")
            }))
        }
        let left = Fixture.report("left", functions: [Fixture.delta(long, branch: "left", edit(from: 1))])
        let right = Fixture.report("right", functions: [Fixture.delta(long, branch: "right", edit(from: 2))])

        var preview: FlowConflictPreview?
        let elapsed = try ContinuousClock().measure {
            preview = try FlowConflictPreview.make(left: left, right: right)
        }

        XCTAssertEqual(preview?.findings.count, 50)
        XCTAssertGreaterThan(preview?.omittedCount ?? 0, count)
        XCTAssertEqual(Set(preview?.findings.map(\.kind) ?? []), [.dataConfluence])
        XCTAssertLessThan(elapsed, .seconds(2), "A 2,000-statement function took \(elapsed).")
    }

    func testAPreviewRoundTripsThroughJSON() throws {
        let scenario = Scenario()
        let preview = try FlowConflictPreview.make(left: scenario.left(), right: scenario.right())
        let data = try JSONEncoder().encode(preview)

        XCTAssertEqual(try JSONDecoder().decode(FlowConflictPreview.self, from: data), preview)
    }
}

/// Two branches whose changes produce every kind of finding.
private struct Scenario {
    typealias Fixture = ConflictFixture
    let shippingTotal = Fixture.shippingTotal
    let checkout = Fixture.straight(
        "checkout",
        path: "Sources/Checkout.swift",
        statements: ["let items = basket.items", "submit(items)"]
    )
    let binding = Fixture.entity(
        "rate",
        qualifiedName: "rate",
        path: Fixture.cartPath,
        container: [],
        lines: 40 ... 41,
        kind: .topLevelBinding
    )

    private var leftFunctions: [FunctionFlowDelta] {
        [
            Fixture.delta(shippingTotal, branch: "left", Fixture.Edit(
                modified: ["s3": "let price = item.cost", "s4": "if price > 20", "s5": "total += price * 2"]
            ))
        ]
    }

    private var rightFunctions: [FunctionFlowDelta] {
        [
            Fixture.delta(shippingTotal, branch: "right", Fixture.Edit(
                modified: ["s5": "total += price + tax", "s6": "count += 2", "s7": "return total * 2"],
                added: [Fixture.Addition(id: "b1", label: "print(item)", before: "s4")]
            )),
            Fixture.delta(checkout, branch: "right", Fixture.Edit(added: [
                Fixture.Addition(id: "b1", label: "let total = cart.shippingTotal(items: items)", before: "s2")
            ]))
        ]
    }

    private var leftEntities: [EntityChange] {
        [
            Fixture.added("discount", qualifiedName: "Cart.discount()"),
            EntityChange(kind: .modified, old: binding, new: binding, confidence: nil)
        ]
    }

    private var rightEntities: [EntityChange] {
        [
            Fixture.added("discount", qualifiedName: "Cart.discount()", lines: 50 ... 52),
            EntityChange(kind: .modified, old: binding, new: binding, confidence: nil)
        ]
    }

    func left() -> RevisionFlowDeltaReport {
        Fixture.report("left", functions: leftFunctions, entities: leftEntities)
    }

    func right() -> RevisionFlowDeltaReport {
        Fixture.report("right", functions: rightFunctions, entities: rightEntities)
    }

    func left(shuffledWith generator: inout ConflictShuffleGenerator) -> RevisionFlowDeltaReport {
        Fixture.report(
            "left",
            functions: leftFunctions.map { Self.shuffle($0, with: &generator) }.shuffled(using: &generator),
            entities: leftEntities.shuffled(using: &generator)
        )
    }

    func right(shuffledWith generator: inout ConflictShuffleGenerator) -> RevisionFlowDeltaReport {
        Fixture.report(
            "right",
            functions: rightFunctions.map { Self.shuffle($0, with: &generator) }.shuffled(using: &generator),
            entities: rightEntities.shuffled(using: &generator)
        )
    }

    private static func shuffle(
        _ function: FunctionFlowDelta,
        with generator: inout ConflictShuffleGenerator
    ) -> FunctionFlowDelta {
        func graph(_ graph: ControlFlowGraph?) -> ControlFlowGraph? {
            graph.map {
                ControlFlowGraph(
                    entityID: $0.entityID,
                    nodes: $0.nodes.shuffled(using: &generator),
                    edges: $0.edges.shuffled(using: &generator),
                    entryID: $0.entryID,
                    exitID: $0.exitID,
                    errorExitID: $0.errorExitID
                )
            }
        }
        func data(_ graph: DataFlowGraph?) -> DataFlowGraph? {
            graph.map { DataFlowGraph(entityID: $0.entityID, edges: $0.edges.shuffled(using: &generator)) }
        }
        return FunctionFlowDelta(
            id: function.id,
            entityChange: function.entityChange,
            editScript: nil,
            oldGraph: graph(function.oldGraph),
            newGraph: graph(function.newGraph),
            nodes: function.nodes.shuffled(using: &generator),
            edges: function.edges.shuffled(using: &generator),
            dataFlow: function.dataFlow.map {
                FunctionDataFlowDelta(oldGraph: data($0.oldGraph), newGraph: data($0.newGraph), edges: [])
            }
        )
    }
}

/// A seeded generator, so a failing shuffle can be replayed.
private struct ConflictShuffleGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
