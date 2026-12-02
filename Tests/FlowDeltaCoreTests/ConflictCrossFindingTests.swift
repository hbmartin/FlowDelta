import FlowDeltaCore
import XCTest

/// Findings across functions and files: call interference, both-add and textual overlap.
final class ConflictCrossFindingTests: XCTestCase {
    private typealias Fixture = ConflictFixture
    private let shippingTotal = Fixture.shippingTotal
    private let checkout = Fixture.straight(
        "checkout",
        path: "Sources/Checkout.swift",
        statements: ["let items = basket.items", "submit(items)"]
    )
    private let callLabel = "let total = cart.shippingTotal(items: items)"

    private var behaviorChange: FunctionFlowDelta {
        Fixture.delta(shippingTotal, branch: "left", Fixture.Edit(modified: ["s4": "if price > 20"]))
    }

    private func addingCall(_ label: String? = nil) -> FunctionFlowDelta {
        Fixture.delta(checkout, branch: "right", Fixture.Edit(added: [
            Fixture.Addition(id: "b1", label: label ?? callLabel, before: "s2")
        ]))
    }

    /// The right branch's call graph: its changed caller calls `callee`, an external name or a function it analyzed.
    private func callGraph(caller: FunctionFlowDelta, callee: CallGraphNode) -> CallGraph {
        let callerID = CallGraphNode.stableID(for: caller.entityChange)
        return CallGraph(
            nodes: [
                CallGraphNode(id: callerID, name: caller.displayName, path: caller.path, state: .modified),
                callee
            ],
            edges: [CallGraphEdge(caller: callerID, callee: callee.id, state: .added)]
        )
    }

    // MARK: Call interference

    func testCallingAFunctionTheOtherBranchChangesIsCallInterference() throws {
        let right = addingCall()
        let external = CallGraphNode(
            id: StableID(rawValue: "external.shippingTotal"),
            name: "shippingTotal",
            state: .retained,
            external: true
        )
        let result = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [behaviorChange]),
            right: Fixture.report("right", functions: [right], callGraph: callGraph(caller: right, callee: external))
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(result.findings.count, 1, "\(result.findings.map(\.kind))")
        XCTAssertEqual(finding.kind, .callInterference)
        XCTAssertEqual(finding.confidence, .medium, "The call graph names the callee, but only by its name.")
        XCTAssertEqual(finding.symbol, "shippingTotal")
        XCTAssertEqual(finding.path, "Sources/Checkout.swift", "The finding sits at the call.")
        XCTAssertEqual(finding.functionName, "checkout()")
        XCTAssertEqual(finding.baseNodeIDs, [checkout.id("s1")])
        XCTAssertEqual(finding.left.label, "Cart.shippingTotal(items:)")
        XCTAssertEqual(finding.left.state, .modified)
        XCTAssertEqual(finding.left.path, Fixture.cartPath)
        XCTAssertEqual(finding.right.label, callLabel)
        XCTAssertEqual(finding.right.state, .added)
    }

    func testACallTheCallGraphResolvesToTheFunctionHasHighConfidence() throws {
        let right = addingCall()
        let internalCallee = CallGraphNode(
            id: StableID(rawValue: "call-node.shippingTotal"),
            name: shippingTotal.qualifiedName,
            path: Fixture.cartPath,
            state: .retained
        )
        let result = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [behaviorChange]),
            right: Fixture.report(
                "right",
                functions: [right],
                callGraph: callGraph(caller: right, callee: internalCallee)
            )
        )

        XCTAssertEqual(result.findings.map(\.confidence), [.high])
    }

    func testACallFoundOnlyInTheLabelHasLowConfidence() throws {
        let result = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [behaviorChange]),
            right: Fixture.report("right", functions: [addingCall()])
        )

        XCTAssertEqual(result.findings.map(\.kind), [.callInterference])
        XCTAssertEqual(result.findings.map(\.confidence), [.low])
    }

    func testCallingARenamedOrRemovedFunctionIsCallInterference() throws {
        let renamed = Fixture.delta(shippingTotal, branch: "left", Fixture.Edit(
            renamed: (name: "shippingCost", qualifiedName: "Cart.shippingCost(items:)")
        ))
        let renaming = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [renamed]),
            right: Fixture.report("right", functions: [addingCall()])
        )
        let rename = try XCTUnwrap(renaming.findings.first)
        XCTAssertEqual(rename.kind, .callInterference)
        XCTAssertTrue(rename.prompt.contains("renames `shippingTotal` to `shippingCost`"), rename.prompt)

        let removing = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [Fixture.removal(shippingTotal, branch: "left")]),
            right: Fixture.report("right", functions: [addingCall()])
        )
        let removal = try XCTUnwrap(removing.findings.first)
        XCTAssertEqual(removal.kind, .callInterference)
        XCTAssertEqual(removal.left.state, .removed)
        XCTAssertTrue(removal.prompt.contains("removes `shippingTotal`"), removal.prompt)
    }

    func testCallsToOtherNamesOrCosmeticChangesAreNotCallInterference() throws {
        let otherName = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [behaviorChange]),
            right: Fixture.report("right", functions: [addingCall("let total = cart.shippingTotals(items)")])
        )
        XCTAssertEqual(otherName.findings, [])

        let cosmetic = Fixture.delta(shippingTotal, branch: "left", Fixture.Edit(
            modified: ["s4": "if price > 10 "],
            noise: ["s4": .formatting]
        ))
        let formatting = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [cosmetic]),
            right: Fixture.report("right", functions: [addingCall()])
        )
        XCTAssertEqual(formatting.findings, [])
    }

    // MARK: Both add

    func testAddingTheSameDeclarationOnBothBranchesIsBothAdd() throws {
        let result = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [], entities: [
                Fixture.added("discount", qualifiedName: "Cart.discount()", lines: 30 ... 32)
            ]),
            right: Fixture.report("right", functions: [], entities: [
                Fixture.added("discount", qualifiedName: "Cart.discount()", lines: 40 ... 45)
            ])
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(result.findings.count, 1)
        XCTAssertEqual(finding.kind, .bothAdd)
        XCTAssertEqual(finding.confidence, .high)
        XCTAssertEqual(finding.functionName, "Cart.discount()")
        XCTAssertNil(finding.functionID)
        XCTAssertEqual(finding.left.range?.start.line, 30)
        XCTAssertEqual(finding.right.range?.start.line, 40)
        XCTAssertEqual(finding.right.state, .added)
    }

    func testAddingInAnotherFileOrContainerIsNotBothAdd() throws {
        let result = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [], entities: [
                Fixture.added("discount", qualifiedName: "Cart.discount()"),
                Fixture.added("total", qualifiedName: "total()", container: [])
            ]),
            right: Fixture.report("right", functions: [], entities: [
                Fixture.added("discount", qualifiedName: "Cart.discount()", path: "Sources/Other.swift"),
                Fixture.added("total", qualifiedName: "total()", container: ["Cart"])
            ])
        )

        XCTAssertEqual(result.findings, [])
    }

    func testBothAddingTheSameFunctionIsBothAdd() throws {
        let added = Fixture.straight("discount", path: Fixture.cartPath, container: ["Cart"], statements: ["return 0"])
        let result = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [Fixture.addition(added, branch: "left")]),
            right: Fixture.report("right", functions: [Fixture.addition(added, branch: "right")])
        )

        XCTAssertEqual(result.findings.map(\.kind), [.bothAdd])
    }

    // MARK: Textual overlap

    func testAddingRightAfterAStatementTheOtherBranchChangesIsTextualOverlap() throws {
        let result = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [
                Fixture.delta(shippingTotal, branch: "left", Fixture.Edit(modified: ["s3": "let price = item.cost"]))
            ]),
            right: Fixture.report("right", functions: [
                Fixture.delta(shippingTotal, branch: "right", Fixture.Edit(added: [
                    Fixture.Addition(id: "b1", label: "print(item)", before: "s4")
                ]))
            ])
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(result.findings.count, 1, "\(result.findings.map(\.kind))")
        XCTAssertEqual(finding.kind, .textualOverlap)
        XCTAssertEqual(finding.confidence, .low, "An insertion only touches the changed line.")
        XCTAssertEqual(finding.functionName, "Cart.shippingTotal(items:)")
        XCTAssertEqual(finding.left.label, "let price = item.cost")
        XCTAssertEqual(finding.right.label, "print(item)")
        XCTAssertEqual(
            finding.prompt,
            "Both branches edit line 5 of `Sources/Cart.swift` in `shippingTotal`. Check how the edits combine."
        )
    }

    func testEditingTheSameDeclarationOutsideFunctionsIsTextualOverlap() throws {
        let binding = Fixture.entity(
            "rate",
            qualifiedName: "rate",
            path: Fixture.cartPath,
            container: [],
            lines: 40 ... 41,
            kind: .topLevelBinding
        )
        let edited = EntityChange(kind: .modified, old: binding, new: binding, confidence: nil)
        let result = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [], entities: [edited]),
            right: Fixture.report("right", functions: [], entities: [edited])
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(finding.kind, .textualOverlap)
        XCTAssertEqual(finding.confidence, .medium)
        XCTAssertNil(finding.functionName)
        XCTAssertEqual(finding.left.label, "rate")
        XCTAssertTrue(finding.prompt.contains("lines 41–42 of `Sources/Cart.swift`"), finding.prompt)
    }

    func testEditsOnSeparateLinesAreNotTextualOverlap() throws {
        let result = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [
                Fixture.delta(shippingTotal, branch: "left", Fixture.Edit(modified: ["s1": "var total = 1"]))
            ]),
            right: Fixture.report("right", functions: [
                Fixture.delta(shippingTotal, branch: "right", Fixture.Edit(added: [
                    Fixture.Addition(id: "b1", label: "print(item)", before: "s4")
                ]))
            ])
        )

        XCTAssertEqual(result.findings, [])
    }
}
