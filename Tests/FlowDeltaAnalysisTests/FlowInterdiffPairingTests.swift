import FlowDeltaAnalysis
import FlowDeltaCore
import Foundation
import XCTest

/// Which changes of two iterations pair as one function: by base identity, across an upstream rename or signature
/// change, by target declaration, or as an addition whose signature changed, and never by a similar body alone.
final class FlowInterdiffPairingTests: XCTestCase {
    private typealias Sources = InterdiffSources
    private let path = InterdiffSources.path

    private func row(_ name: String, in interdiff: FlowInterdiff) throws -> FlowInterdiffRow {
        try XCTUnwrap(interdiff.rows.first { $0.qualifiedName.hasPrefix(name + "(") }, "No row for \(name)")
    }

    func testALoneMainInEachOfTwoFilesDoesNotPair() async throws {
        let main = { (call: String) in "func main() {\n    \(call)\n}\n" }
        let base = ["Tools/A.swift": main("run()"), "Tools/B.swift": main("run()")]

        let interdiff = try await Sources.interdiff(
            previous: (base, ["Tools/A.swift": main("run(1)"), "Tools/B.swift": main("run()")]),
            current: (base, ["Tools/A.swift": main("run()"), "Tools/B.swift": main("run(1)")])
        )

        XCTAssertEqual(interdiff.rows.map(\.marker), [.dropped, .introduced])
        XCTAssertEqual(interdiff.rows.map(\.path), ["Tools/A.swift", "Tools/B.swift"])

        let rebased = try await Sources.interdiff(
            previous: (base, ["Tools/A.swift": main("run(1)"), "Tools/B.swift": main("run()")]),
            current: (
                base.merging(["Tools/C.swift": main("run()")]) { $1 },
                ["Tools/A.swift": main("run()"), "Tools/B.swift": main("run(1)"), "Tools/C.swift": main("run()")]
            ),
            withUpstream: true
        )
        XCTAssertEqual(rebased.rows.map(\.marker), [.dropped, .introduced])
    }

    func testAnEditMovedToASiblingMethodDoesNotPair() async throws {
        let method = { (name: String, step: String) in
            """
                func \(name)(values: [Int]) -> Int {
                    var total = 0
                    for value in values {
                        total += value * \(step)
                    }
                    return total
                }
            """
        }
        let type = { (first: String, second: String) in
            "struct Foo {\n\(method("a", first))\n\n\(method("b", second))\n}\n"
        }
        let base = [path: type("2", "2")]

        let interdiff = try await Sources.interdiff(
            previous: (base, [path: type("3", "2")]),
            current: (base, [path: type("2", "3")])
        )

        XCTAssertEqual(interdiff.rows.map(\.marker), [.dropped, .introduced])
        XCTAssertEqual(interdiff.rows.map(\.qualifiedName), ["Foo.a(values: [Int])", "Foo.b(values: [Int])"])
    }

    func testAFunctionMovedToDifferentFilesInEachIterationDiffersInLocation() async throws {
        let base = ["Sources/A.swift": Sources.file(Sources.legacyCheck, Sources.discount())]
        let left = Sources.file(Sources.legacyCheck)

        let interdiff = try await Sources.interdiff(
            previous: (base, ["Sources/A.swift": left, "Sources/B.swift": Sources.file(Sources.discount())]),
            current: (base, ["Sources/A.swift": left, "Sources/C.swift": Sources.file(Sources.discount())])
        )

        let discount = try row("discount", in: interdiff)
        XCTAssertEqual(discount.marker, .differs)
        XCTAssertEqual(discount.reasons, [.location])
        XCTAssertEqual(discount.path, "Sources/C.swift")
        XCTAssertEqual(discount.previous?.path, "Sources/B.swift")
        XCTAssertEqual(interdiff.rows.count, 1)
    }

    func testAFunctionBothIterationsAddUnderDifferentFilesPairs() async throws {
        let interdiff = try await Sources.interdiff(
            previous: ([:], ["Sources/New.swift": Sources.file(Sources.newHelper)]),
            current: ([:], ["Sources/Renamed.swift": Sources.file(Sources.newHelper)])
        )

        XCTAssertEqual(interdiff.rows.map(\.marker), [.differs])
        XCTAssertEqual(interdiff.rows.first?.reasons, [.location])
    }

    func testAnAddedFunctionThatGainsAParameterPairsWithADeclarationDifference() async throws {
        let file = "Sources/Discount.swift"
        let discount = { (parameters: String, rate: String) in
            Sources.file("""
            func applyDiscount(\(parameters)) -> Int {
                let cents = total * \(rate)
                return total - cents / 100
            }
            """)
        }

        let interdiff = try await Sources.interdiff(
            previous: ([:], [file: discount("to total: Int", "10")]),
            current: ([:], [file: discount("to total: Int, rate: Int", "rate")])
        )

        XCTAssertEqual(interdiff.rows.map(\.marker), [.differs])
        XCTAssertEqual(interdiff.rows.first?.reasons, [.statements, .declaration])
        XCTAssertEqual(interdiff.rows.first?.previous?.qualifiedName, "applyDiscount(to total: Int)")
    }

    func testATypeScriptFunctionBothIterationsAddPairsWhenAFormatterRewrapsItsParameters() async throws {
        let file = "src/discount.ts"
        let body = "  const discount = total * rate;\n  return total - discount;\n}\n"
        let oneLine = "export function applyDiscount(total: number, rate: number): number {\n" + body
        let wrapped = "export function applyDiscount(\n  total: number,\n  rate: number,\n): number {\n" + body

        let interdiff = try await Sources.interdiff(
            previous: ([:], [file: oneLine]),
            current: ([:], [file: wrapped]),
            options: FlowInterdiffOptions(includeUnchanged: true)
        )

        XCTAssertEqual(interdiff.rows.count, 1)
        XCTAssertEqual(interdiff.rows.first?.previous?.kind, .added)
        XCTAssertEqual(interdiff.rows.first?.current?.kind, .added)
        XCTAssertEqual(interdiff.rows.first?.comparison, .flow)
    }

    func testARebaseOverAnUpstreamParameterPairsAFunctionTheBranchChanges() async throws {
        let base1 = Sources.file(Sources.legacyCheck, Sources.shippingTotal)
        let base2 = Sources.file(Sources.legacyCheck, Sources.shippingTotal.replacingOccurrences(
            of: "(items: [Int])",
            with: "(items: [Int], fee: Int)"
        ).replacingOccurrences(of: "var total = 0", with: "var total = fee"))
        let guarded = { (source: String) in
            source.replacingOccurrences(
                of: "{\n    var total",
                with: "{\n    guard !items.isEmpty else { return 0 }\n    var total"
            )
        }

        let interdiff = try await Sources.interdiff(
            previous: ([path: base1], [path: guarded(base1)]),
            current: ([path: base2], [path: guarded(base2)])
        )

        XCTAssertEqual(interdiff.rows.map(\.marker), [.differs])
        let shipping = try row("shippingTotal", in: interdiff)
        XCTAssertTrue(shipping.qualifiedName.hasSuffix("fee: Int)"), shipping.qualifiedName)
        XCTAssertEqual(shipping.reasons, [.statements, .declaration, .baseMoved])
        XCTAssertEqual(shipping.rebasedNodeCount, shipping.differingNodeCount)
    }

    func testARebaseOverAnUpstreamFileRenamePairsByTheUpstreamChange() async throws {
        let cart = "Sources/Cart.swift"
        let basket = "Sources/Basket.swift"
        let base = Sources.file(Sources.legacyCheck, Sources.shippingTotal)
        let head = Sources.file(Sources.legacyCheck, Sources.guardedShippingTotal)

        let interdiff = try await Sources.interdiff(
            previous: ([cart: base], [cart: head]),
            current: ([basket: base], [basket: head]),
            withUpstream: true
        )
        let removed = try await Sources.interdiff(
            previous: ([cart: base], [cart: head]),
            current: ([basket: base], [basket: Sources.file(Sources.legacyCheck)]),
            withUpstream: true
        )

        let shipping = try row("shippingTotal", in: interdiff)
        XCTAssertEqual(interdiff.rows.count, 1)
        XCTAssertEqual(shipping.reasons, [.location, .baseMoved])
        XCTAssertEqual(shipping.path, basket)
        XCTAssertEqual(shipping.previous?.path, cart)
        let dropped = try row("shippingTotal", in: removed)
        XCTAssertEqual(removed.rows.count, 1)
        XCTAssertEqual(dropped.marker, .differs)
        XCTAssertEqual(dropped.current?.kind, .removed)
        XCTAssertEqual(dropped.path, basket)
    }

    func testARebaseOverAnUpstreamFileRenameInARepositoryPairsTheFunction() async throws {
        let repository = try InterdiffGitRepository()
        let base = Sources.file(Sources.legacyCheck, Sources.shippingTotal)
        let head = Sources.file(Sources.legacyCheck, Sources.guardedShippingTotal)
        try repository.write(base, to: "Sources/Cart.swift")
        let firstBase = try repository.commit("Base")
        try repository.git("checkout", "-q", "-b", "topic")
        try repository.write(head, to: "Sources/Cart.swift")
        let firstHead = try repository.commit("Iteration 1")
        try repository.git("checkout", "-q", "main")
        try repository.git("mv", "Sources/Cart.swift", "Sources/Basket.swift")
        let secondBase = try repository.commit("Rename upstream")
        try repository.git("checkout", "-q", "-b", "topic-v2")
        try repository.write(head, to: "Sources/Basket.swift")
        let secondHead = try repository.commit("Iteration 2")
        let loaded = LoadedSpecs()

        let interdiff = try await FlowInterdiffAnalyzer().interdiff(
            previous: .commits(firstBase, firstHead),
            current: .commits(secondBase, secondHead)
        ) { spec in
            await loaded.append(spec)
            return try repository.comparison(spec)
        }

        let shipping = try row("shippingTotal", in: interdiff)
        XCTAssertEqual(interdiff.rows.count, 1)
        XCTAssertEqual(shipping.reasons, [.location, .baseMoved])
        XCTAssertEqual(shipping.path, "Sources/Basket.swift")
        let specs = await loaded.specs
        XCTAssertEqual(specs.last, .commits(firstBase, secondBase))
        XCTAssertEqual(specs.count, 3)
    }
}

/// The specs a loader was asked for, in order.
private actor LoadedSpecs {
    private(set) var specs: [RevisionSpec] = []

    func append(_ spec: RevisionSpec) {
        specs.append(spec)
    }
}
