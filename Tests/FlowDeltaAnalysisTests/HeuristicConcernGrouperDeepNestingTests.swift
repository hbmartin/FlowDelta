@testable import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// The concern grouper's walks over a body keep their own stack, so a body nested thousands of levels deep cannot
/// overflow the thread that a synchronous `analyze` runs on, which may have a stack of only 512 KB. The names a body
/// uses depend on its tokens' order, and a type's own change on the order of its own tokens, so the walks keep it.
final class HeuristicConcernGrouperDeepNestingTests: XCTestCase {
    func testTheTokensOfADeeplyNestedBodyFitASmallStackInSourceOrder() throws {
        let body = DeepNesting.nestedCalls()

        let read = try XCTUnwrap(DeepNesting.onSmallStack {
            HeuristicConcernGrouper.BodyTokens(body: body, language: .python, skipping: [], typeParameters: nil)
        }, "the walk crashed or did not finish")

        XCTAssertEqual(read.tokens, DeepNesting.nestedCallTokens)
        XCTAssertEqual(read.identifiers, Set(stride(from: 0, to: 2 * DeepNesting.depth, by: 2)))
        XCTAssertEqual(read.typeIdentifiers, [])
        withExtendedLifetime(body) {}
    }

    func testTheTokensOfDeeplyNestedFormatSpecifiersFitASmallStackInSourceOrder() throws {
        // `f"{x0:{x1:{…{x4999}…}}}"`, as Python reads it.
        var specifier: SyntaxNode?
        for level in (1 ..< DeepNesting.depth).reversed() {
            let expression = DeepNesting.node("x-\(level)", "identifier", field: "expression", text: "x\(level)")
            let format = DeepNesting.node(
                "format-\(level)",
                "format_expression",
                children: [expression] + (specifier.map { [$0] } ?? [])
            )
            let id = "specifier-\(level)"
            specifier = DeepNesting.node(id, "format_specifier", field: "format_specifier", children: [format])
        }
        let first = DeepNesting.node("x-0", "identifier", field: "expression", text: "x0")
        let interpolation = DeepNesting.node(
            "interpolation",
            "interpolation",
            children: [first] + (specifier.map { [$0] } ?? [])
        )
        let body = DeepNesting.node("block", "block", children: [
            DeepNesting.node("string", "string", children: [interpolation])
        ])

        let read = try XCTUnwrap(DeepNesting.onSmallStack {
            HeuristicConcernGrouper.BodyTokens(body: body, language: .python, skipping: [], typeParameters: nil)
        }, "the walk crashed or did not finish")

        // A literal reads as an empty token, and so does the end of each expression interpolated into it.
        XCTAssertEqual(read.tokens, [""] + (0 ..< DeepNesting.depth).flatMap { ["x\($0)", ""] })
        XCTAssertEqual(read.identifiers, Set(stride(from: 1, to: 2 * DeepNesting.depth, by: 2)))
        withExtendedLifetime(body) {}
    }

    func testTheOwnTokensOfADeeplyNestedTypeFitASmallStackInSourceOrder() throws {
        let type = SourceEntity(
            id: StableID(rawValue: "type"),
            kind: .type,
            name: "Deep",
            qualifiedName: "Deep",
            path: "deep.py",
            range: DeepNesting.zeroRange,
            body: DeepNesting.nestedCalls()
        )

        let tokens = try XCTUnwrap(DeepNesting.onSmallStack {
            HeuristicConcernGrouper.ownTokens(of: type, members: [])
        }, "the walk crashed or did not finish")

        XCTAssertEqual(tokens, DeepNesting.nestedCallTokens)
        withExtendedLifetime(type) {}
    }
}
