import FlowDeltaCore
import XCTest

/// Changes to declarations rather than statements: renames, header changes and removed types.
final class ConflictDeclarationTests: XCTestCase {
    private typealias Fixture = ConflictFixture
    private let shippingTotal = Fixture.shippingTotal

    private func preview(_ left: Fixture.Edit, _ right: Fixture.Edit) throws -> FlowConflictPreview {
        try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [Fixture.delta(shippingTotal, branch: "left", left)]),
            right: Fixture.report("right", functions: [Fixture.delta(shippingTotal, branch: "right", right)])
        )
    }

    private func renaming(to name: String) -> Fixture.Edit {
        Fixture.Edit(renamed: (name: name, qualifiedName: "Cart.\(name)(items:)"))
    }

    // MARK: Renames

    func testBothBranchesRenamingAFunctionIsSameStatement() throws {
        let result = try preview(renaming(to: "shippingCost"), renaming(to: "shippingFee"))

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(result.findings.count, 1, "\(result.findings.map(\.kind))")
        XCTAssertEqual(finding.kind, .sameStatement)
        XCTAssertEqual(finding.confidence, .high)
        XCTAssertEqual(finding.path, Fixture.cartPath)
        XCTAssertEqual(finding.functionName, "Cart.shippingTotal(items:)")
        XCTAssertEqual(finding.functionID, shippingTotal.entity.id)
        XCTAssertEqual(finding.left.label, "Cart.shippingCost(items:)")
        XCTAssertEqual(finding.right.label, "Cart.shippingFee(items:)")
        XCTAssertEqual(finding.left.state, .modified)
        XCTAssertEqual(
            finding.prompt,
            "Both branches rename `shippingTotal`: to `shippingCost` on the left and `shippingFee` on the right. "
                + "Check which name to keep."
        )

        let sameName = try preview(renaming(to: "shippingCost"), renaming(to: "shippingCost"))
        XCTAssertEqual(sameName.findings.map(\.kind), [.sameStatement])
        XCTAssertEqual(sameName.findings.map(\.confidence), [.medium], "The same new name is one edit made twice.")
    }

    func testBothBranchesRenamingATypeIsSameStatement() throws {
        func renamed(to name: String) -> EntityChange {
            let type = Fixture.entity(
                "Cart",
                qualifiedName: "Cart",
                path: Fixture.cartPath,
                container: [],
                lines: 0 ... 50,
                kind: .type,
                header: ["struct"]
            )
            let new = Fixture.entity(
                name,
                qualifiedName: name,
                path: Fixture.cartPath,
                container: [],
                lines: 0 ... 50,
                kind: .type,
                header: ["struct"]
            )
            return EntityChange(kind: .renamed, old: type, new: new, confidence: nil)
        }
        let result = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [], entities: [renamed(to: "Basket")]),
            right: Fixture.report("right", functions: [], entities: [renamed(to: "Trolley")])
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(result.findings.count, 1, "\(result.findings.map(\.kind))")
        XCTAssertEqual(finding.kind, .sameStatement)
        XCTAssertNil(finding.functionName, "A type is not a function.")
        XCTAssertEqual([finding.left.label, finding.right.label], ["Basket", "Trolley"])
    }

    // MARK: Headers

    func testChangingTheSameDeclarationHeaderIsTextualOverlap() throws {
        let addingRate = Fixture.Edit(header: ["func", "(", "items", ":", "[Item]", ",", "rate", ":", "Int", ")"])
        let addingTax = Fixture.Edit(header: ["func", "(", "items", ":", "[Item]", ",", "tax", ":", "Int", ")"])

        let bothHeaders = try preview(addingRate, addingTax)
        let finding = try XCTUnwrap(bothHeaders.findings.first)
        XCTAssertEqual(bothHeaders.findings.count, 1, "\(bothHeaders.findings.map(\.kind))")
        XCTAssertEqual(finding.kind, .textualOverlap)
        XCTAssertEqual(finding.confidence, .medium)
        XCTAssertEqual(finding.functionName, "Cart.shippingTotal(items:)")
        XCTAssertEqual(finding.left.label, "Cart.shippingTotal(items:)")
        XCTAssertEqual(
            finding.prompt,
            "Both branches edit line 2 of `Sources/Cart.swift` in `shippingTotal`. Check how the edits combine."
        )

        let headerAndRename = try preview(addingRate, renaming(to: "shippingCost"))
        XCTAssertEqual(headerAndRename.findings.map(\.kind), [.textualOverlap])
        XCTAssertEqual(headerAndRename.findings.first?.right.label, "Cart.shippingCost(items:)")
    }

    func testRemovingAFunctionTheOtherBranchRenamesIsOneFinding() throws {
        let result = try FlowConflictPreview.make(
            left: Fixture.report("left", functions: [Fixture.removal(shippingTotal, branch: "left")]),
            right: Fixture.report("right", functions: [
                Fixture.delta(shippingTotal, branch: "right", renaming(to: "shippingCost"))
            ])
        )

        let finding = try XCTUnwrap(result.findings.first)
        XCTAssertEqual(result.findings.count, 1, "\(result.findings.map(\.kind))")
        XCTAssertEqual(finding.kind, .sameStatement)
        XCTAssertEqual(finding.left.state, .removed)
        XCTAssertEqual(finding.right.label, "Cart.shippingCost(items:)")
    }

    // MARK: Removed types

    func testRemovingATypeAddsNothingToTheFindingsOfItsRemovedMembers() throws {
        let type = Fixture.entity(
            "Cart",
            qualifiedName: "Cart",
            path: Fixture.cartPath,
            container: [],
            lines: 0 ... 50,
            kind: .type,
            header: ["struct"]
        )
        let result = try FlowConflictPreview.make(
            left: Fixture.report(
                "left",
                functions: [Fixture.removal(shippingTotal, branch: "left")],
                entities: [EntityChange(kind: .removed, old: type, new: nil, confidence: nil)]
            ),
            right: Fixture.report("right", functions: [
                Fixture.delta(shippingTotal, branch: "right", Fixture.Edit(modified: [
                    "s1": "var total = 1",
                    "s5": "total += price * 2",
                    "s7": "return total * 2"
                ]))
            ])
        )

        XCTAssertEqual(result.findings.map(\.kind), [.sameStatement], "\(result.findings.map(\.prompt))")
        XCTAssertEqual(result.findings.first?.left.label, "Cart.shippingTotal(items:)")
    }
}
