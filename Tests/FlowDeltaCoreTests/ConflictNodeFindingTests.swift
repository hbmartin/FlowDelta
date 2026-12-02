import FlowDeltaCore
import XCTest

/// Findings inside one function both branches change: the same statement, data confluence and control confluence.
final class ConflictNodeFindingTests: XCTestCase {
    private typealias Fixture = ConflictFixture
    private let function = Fixture.shippingTotal

    private func preview(
        _ left: Fixture.Edit,
        _ right: Fixture.Edit,
        options: FlowConflictOptions = .init()
    ) throws -> FlowConflictPreview {
        try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [Fixture.delta(function, branch: "left", left)]),
            right: Fixture.report("right", functions: [Fixture.delta(function, branch: "right", right)]),
            options: options
        )
    }

    // MARK: Same statement

    func testBothBranchesModifyingOneStatementIsSameStatement() throws {
        let result = try preview(
            Fixture.Edit(modified: ["s5": "total += price * 2"]),
            Fixture.Edit(modified: ["s5": "total += price + tax"])
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(result.findings.count, 1, "\(result.findings.map(\.kind))")
        XCTAssertEqual(finding.kind, .sameStatement)
        XCTAssertEqual(finding.confidence, .high)
        XCTAssertEqual(finding.path, Fixture.cartPath)
        XCTAssertEqual(finding.functionName, "Cart.shippingTotal(items:)")
        XCTAssertEqual(finding.functionID, function.entity.id)
        XCTAssertEqual(finding.baseNodeIDs, [function.id("s5")])
        XCTAssertEqual(finding.left.label, "total += price * 2")
        XCTAssertEqual(finding.left.state, .modified)
        XCTAssertEqual(finding.right.label, "total += price + tax")
        XCTAssertEqual(finding.right.path, Fixture.cartPath)
        XCTAssertEqual(finding.right.range?.start.line, 6)
        XCTAssertEqual(
            finding.prompt,
            "Both branches change `total += price` in `shippingTotal`. Check the combined result."
        )
    }

    func testRemovingAStatementTheOtherBranchModifiesIsSameStatement() throws {
        let result = try preview(
            Fixture.Edit(removed: ["s6"]),
            Fixture.Edit(modified: ["s6": "count += 2"])
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(finding.kind, .sameStatement)
        XCTAssertEqual(finding.left.state, .removed)
        XCTAssertEqual(finding.left.label, "count += 1")
        XCTAssertEqual(finding.left.range?.start.line, 7, "A removed statement is located in the base.")
        XCTAssertEqual(finding.right.state, .modified)
        XCTAssertEqual(finding.baseNodeIDs, [function.id("s6")])
        XCTAssertTrue(finding.prompt.contains("The left branch removes `count += 1`"), finding.prompt)
    }

    func testBothBranchesAddingAtTheSamePlaceIsSameStatement() throws {
        let result = try preview(
            Fixture.Edit(added: [Fixture.Addition(id: "a1", label: "log(total)", before: "s7")]),
            Fixture.Edit(added: [Fixture.Addition(id: "b1", label: "audit(total)", before: "s7")])
        )

        let finding = try XCTUnwrap(result.findings.first { $0.kind == .sameStatement })
        XCTAssertEqual(finding.confidence, .medium)
        XCTAssertEqual(finding.baseNodeIDs, [function.id("s2")], "Added code stands at the base node it follows.")
        XCTAssertEqual(finding.left.state, .added)
        XCTAssertEqual(finding.left.label, "log(total)")
        XCTAssertEqual(finding.right.label, "audit(total)")
    }

    func testAddingAfterTheSameStatementOnDifferentBranchesOfItIsNotSameStatement() throws {
        // The loop header leads into its body on one edge and past the loop on the other.
        let result = try preview(
            Fixture.Edit(added: [Fixture.Addition(id: "a1", label: "log(item)", before: "s3")]),
            Fixture.Edit(added: [Fixture.Addition(id: "b1", label: "audit(total)", before: "s7")])
        )

        XCTAssertFalse(result.findings.contains { $0.kind == .sameStatement }, "\(result.findings)")
    }

    func testModifyingDifferentStatementsIsNotSameStatement() throws {
        let result = try preview(
            Fixture.Edit(modified: ["s1": "var total = 1"]),
            Fixture.Edit(modified: ["s3": "let price = item.cost"])
        )

        XCTAssertEqual(result.findings, [], "The statements share no line, data or decision.")
    }

    func testNoiseIsNotABehavioralChange() throws {
        let result = try preview(
            Fixture.Edit(modified: ["s5": "total += price "], noise: ["s5": .formatting]),
            Fixture.Edit(modified: ["s5": "total += price + tax"])
        )

        XCTAssertEqual(result.findings.map(\.kind), [.textualOverlap], "Only the lines still overlap.")
    }

    func testRemovingTheFunctionTheOtherBranchChangesIsOneFinding() throws {
        let result = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [Fixture.removal(function, branch: "left")]),
            right: Fixture.report("right", functions: [Fixture.delta(function, branch: "right", Fixture.Edit(
                modified: ["s5": "total += price + tax", "s6": "count += 2"]
            ))])
        )

        XCTAssertEqual(result.findings.count, 1, "\(result.findings.map(\.kind))")
        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(finding.kind, .sameStatement)
        XCTAssertEqual(finding.confidence, .high)
        XCTAssertEqual(finding.baseNodeIDs, [function.id("s5"), function.id("s6")])
        XCTAssertEqual(finding.left.state, .removed)
        XCTAssertEqual(finding.left.label, "Cart.shippingTotal(items:)")
        XCTAssertEqual(finding.right.label, "total += price + tax")
        XCTAssertTrue(finding.prompt.hasPrefix("The left branch removes `shippingTotal`"), finding.prompt)
    }

    // MARK: Data confluence

    func testChangingADefinitionAndItsUseIsDataConfluence() throws {
        let result = try preview(
            Fixture.Edit(modified: ["s3": "let price = item.price * 2"]),
            Fixture.Edit(modified: ["s5": "total += price + tax"])
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(result.findings.count, 1, "\(result.findings.map(\.kind))")
        XCTAssertEqual(finding.kind, .dataConfluence)
        XCTAssertEqual(finding.confidence, .high)
        XCTAssertEqual(finding.symbol, "price")
        XCTAssertEqual(finding.baseNodeIDs, [function.id("s3"), function.id("s5")])
        XCTAssertEqual(finding.left.label, "let price = item.price * 2")
        XCTAssertEqual(finding.right.label, "total += price + tax")
    }

    func testDataConfluenceRunsInBothDirections() throws {
        let result = try preview(
            Fixture.Edit(modified: ["s5": "total += price + tax"]),
            Fixture.Edit(modified: ["s3": "let price = item.price * 2"])
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(finding.kind, .dataConfluence)
        XCTAssertEqual(finding.left.label, "total += price + tax")
        XCTAssertEqual(finding.right.label, "let price = item.price * 2")
        XCTAssertTrue(finding.prompt.contains("the right branch changes `let price = item.price`"), finding.prompt)
    }

    func testDataConfluenceFollowsDefUseEdgesUpToTheHopLimit() throws {
        let left = Fixture.Edit(modified: ["s3": "let price = item.price * 2"])
        let right = Fixture.Edit(modified: ["s7": "return total * 2"])

        let twoHops = try XCTUnwrap(preview(left, right).findings.first)
        XCTAssertEqual(twoHops.kind, .dataConfluence)
        XCTAssertEqual(twoHops.confidence, .medium)
        XCTAssertEqual(twoHops.symbol, "price")
        XCTAssertTrue(twoHops.prompt.contains("through `total`"), twoHops.prompt)

        XCTAssertEqual(try preview(left, right, options: FlowConflictOptions(maxDataHops: 1)).findings, [])
    }

    func testAddingAUseOfAChangedDefinitionIsDataConfluence() throws {
        let result = try preview(
            Fixture.Edit(modified: ["s3": "let price = item.price * 2"]),
            Fixture.Edit(added: [Fixture.Addition(
                id: "b1",
                label: "log(price)",
                before: "s4",
                reads: [(symbol: "price", definition: "s3")]
            )])
        )

        let finding = try XCTUnwrap(result.findings.first { $0.kind == .dataConfluence })
        XCTAssertEqual(finding.confidence, .medium)
        XCTAssertEqual(finding.symbol, "price")
        XCTAssertEqual(finding.right.state, .added)
        XCTAssertEqual(finding.right.label, "log(price)")
    }

    func testAUseTheChangedDefinitionDoesNotReachIsNotDataConfluence() throws {
        let result = try preview(
            Fixture.Edit(modified: ["s3": "let price = item.price * 2"]),
            Fixture.Edit(modified: ["s6": "count += 2"])
        )

        XCTAssertFalse(result.findings.contains { $0.kind == .dataConfluence }, "\(result.findings)")
    }

    // MARK: Control confluence

    func testChangingADecisionAndAStatementItControlsIsControlConfluence() throws {
        let result = try preview(
            Fixture.Edit(modified: ["s4": "if price > 20"]),
            Fixture.Edit(modified: ["s6": "count += 2"])
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(result.findings.count, 1, "Overlapping lines collapse into the more severe kind.")
        XCTAssertEqual(finding.kind, .controlConfluence)
        XCTAssertEqual(finding.confidence, .high)
        XCTAssertEqual(finding.baseNodeIDs, [function.id("s4"), function.id("s6")])
        XCTAssertEqual(finding.left.label, "if price > 20")
        XCTAssertEqual(finding.right.label, "count += 2")
    }

    func testControlConfluenceThroughAnEnclosingDecisionHasMediumConfidence() throws {
        let result = try preview(
            Fixture.Edit(modified: ["s2": "for item in items.prefix(3)"]),
            Fixture.Edit(modified: ["s6": "count += 2"])
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(finding.kind, .controlConfluence)
        XCTAssertEqual(finding.confidence, .medium)
    }

    func testAddingAStatementUnderAChangedDecisionIsControlConfluence() throws {
        let result = try preview(
            Fixture.Edit(modified: ["s4": "if price > 20"]),
            Fixture.Edit(added: [Fixture.Addition(id: "b1", label: "audit()", before: "s5")])
        )

        let finding = try XCTUnwrap(result.findings.first { $0.kind == .controlConfluence })
        XCTAssertEqual(finding.confidence, .medium)
        XCTAssertEqual(finding.right.state, .added)
        XCTAssertEqual(finding.right.label, "audit()")
        XCTAssertEqual(finding.baseNodeIDs, [function.id("s4")])
    }

    func testAStatementAfterTheChangedDecisionIsNotControlConfluence() throws {
        let result = try preview(
            Fixture.Edit(modified: ["s4": "if price > 20"]),
            Fixture.Edit(modified: ["s1": "var total = 1"])
        )

        XCTAssertEqual(result.findings, [])
    }
}
