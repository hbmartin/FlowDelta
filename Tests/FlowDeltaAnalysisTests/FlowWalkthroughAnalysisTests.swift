import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

final class FlowWalkthroughAnalysisTests: XCTestCase {
    func testReorderedBlockInteriorRemainsInTheWalkthroughUnderHideCosmetic() throws {
        let report = try analyze(
            path: "order.js",
            language: .javascript,
            old: """
            function order() {
                const stamp = 1;
                sink("bravo");
                box.close();
                total += 2;
                counter++;
                flush(data, result);
                cleanup();
            }
            """,
            new: """
            function order() {
                total += 2;
                counter++;
                flush(data, result);
                const stamp = 1;
                sink("bravo")
                box.close();
                cleanup()
            }
            """
        )
        let function = try XCTUnwrap(report.functionDeltas.first)
        let moved = try XCTUnwrap(function.nodes.first { $0.new?.label == "sink(\"bravo\")" })
        let cleanup = try XCTUnwrap(function.nodes.first { $0.new?.label == "cleanup()" })
        XCTAssertEqual(moved.noise, .optionalSyntax)
        let retainedEdges = function.edges.filter { $0.state == .retained }
        let retainedIncoming = retainedEdges.contains { $0.new?.target == moved.new?.id }
        let retainedOutgoing = retainedEdges.contains { $0.new?.source == moved.new?.id }
        XCTAssertTrue(retainedIncoming && retainedOutgoing)
        let filtered = FlowNoiseFilter.apply(.hideCosmetic, to: function)
        XCTAssertEqual(filtered.hiddenNodeIDs, [cleanup.id])
        XCTAssertEqual(FlowNoiseFilter.hiddenNodeCount(.hideCosmetic, in: report), 1)
        XCTAssertEqual(filtered.function.nodes.first { $0.id == moved.id }?.state, .modified)
        let step = try XCTUnwrap(FlowWalkthrough.steps(for: report, policy: .hideCosmetic).first {
            $0.kind == .controlFlow && $0.narration.hasPrefix("Reorders")
        })
        XCTAssertTrue(step.nodeIDs.contains(moved.id))
        XCTAssertFalse(step.nodeIDs.contains(cleanup.id))
    }

    func testDeclarationAndEdgeOnlyChangesHaveAnchoredSteps() throws {
        let header = try analyze(
            path: "load.py",
            language: .python,
            old: "def load():\n    return 1\n",
            new: "async def load():\n    return 1\n"
        )
        let headerSteps = FlowWalkthrough.steps(for: header, policy: .hideCosmetic)
        XCTAssertEqual(headerSteps.map(\.kind), [.declaration])
        XCTAssertNotNil(headerSteps.first?.entityID)

        let reordered = try analyze(
            path: "order.js",
            language: .javascript,
            old: "function order() { first(); second(); }",
            new: "function order() { second(); first(); }"
        )
        let edgeSteps = FlowWalkthrough.steps(for: reordered, policy: .hideCosmetic)
        XCTAssertEqual(edgeSteps.map(\.kind), [.controlFlow])
        XCTAssertEqual(edgeSteps.first?.edgeIDs?.count, 6)
    }

    func testOverloadsEachGetOneSourceBackedStepEvenWithACollidingHostOrder() throws {
        let report = try analyze(
            path: "value.swift",
            language: .swift,
            old: nil,
            new: "func value() -> Int { return 1 }\nfunc value() -> String { return \"one\" }\n"
        )
        let order = report.functionDeltas.map(\.id)
        XCTAssertEqual(Set(order).count, 1, "The legacy function IDs collide")
        let steps = FlowWalkthrough.steps(for: report, policy: .showAll, functionOrder: order)
        XCTAssertEqual(Set(steps.map(\.id)).count, 2)
        XCTAssertEqual(Set(steps.compactMap(\.entityID)).count, 2)
        XCTAssertEqual(Set(steps.map(\.narration)), ["Adds `return 1`", "Adds `return \"one\"`"])
    }

    private func analyze(
        path: String, language: SourceLanguage, old: String?, new: String
    ) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [FileComparison(
            old: old.map { SourceSnapshot(path: path, revision: base, language: language, text: $0) },
            new: SourceSnapshot(path: path, revision: target, language: language, text: new)
        )]))
    }

    func testAnInsertedGuardIsOneStepThatNamesWhatItAffects() throws {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let file = FileComparison(
            old: SourceSnapshot(path: "Cart.swift", revision: base, language: .swift, text: """
            func total(items: [Int]) -> Int {
                var sum = 0
                for item in items { sum += item }
                return sum
            }
            """),
            new: SourceSnapshot(path: "Cart.swift", revision: target, language: .swift, text: """
            func total(items: [Int]) -> Int {
                guard items.isEmpty == false else { return 0 }
                var sum = 0
                for item in items { sum += item }
                return sum
            }
            """)
        )
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [file]))
        let steps = FlowWalkthrough.steps(for: report, policy: .hideCosmetic)
        let first = try XCTUnwrap(steps.first)
        XCTAssertTrue(first.narration.hasPrefix("Adds `guard items.isEmpty == false"), first.narration)
        XCTAssertTrue(first.narration.contains("by control"), first.narration)
        XCTAssertFalse(first.affectedNodeIDs.isEmpty)
        XCTAssertTrue(first.functionName.hasPrefix("total"))
    }
}
