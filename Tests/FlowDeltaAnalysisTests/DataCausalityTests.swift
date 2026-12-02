@testable import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Data links name the symbol they carry and how the dependency changed; overwritten definitions come from kills.
final class DataCausalityTests: XCTestCase {
    typealias Probe = CausalityProbe

    // MARK: Data links

    func testChangedDefinitionAffectsItsUsesThroughItsSymbol() throws {
        let old = """
        func price(base: Int, rate: Int) -> Int {
            let fee = base * 2
            let tax = base * rate
            return fee + tax
        }
        """
        let function = try Probe.function(old, old.replacingOccurrences(of: "base * 2", with: "base * 3"))

        let result = try Probe.node("return fee + tax", in: function)
        XCTAssertEqual(result.state, .affected)
        XCTAssertEqual(result.causality.map(\.basis), [.data])
        XCTAssertEqual(result.causality.map(\.symbol), ["fee"])
        XCTAssertEqual(result.causality.map(\.mechanism), [.definitionChanged])
        XCTAssertEqual(result.causality.map(\.explanation), ["The definition of fee changed."])
        XCTAssertEqual(result.confluentSymbols, [])
    }

    func testAddedDefinitionAddsAndRemovesDependencies() throws {
        let function = try Probe.function("""
        func run(base: Int) -> Int {
            var total = base
            log(total)
            return total
        }
        """, """
        func run(base: Int) -> Int {
            var total = base
            total = clamp(total)
            log(total)
            return total
        }
        """)

        let log = try Probe.node("log(total)", in: function)
        let mechanisms = log.causality.map { "\($0.symbol ?? "–") \($0.mechanism?.rawValue ?? "–")" }.sorted()
        XCTAssertEqual(mechanisms, ["total dependencyAdded", "total dependencyRemoved"])
        XCTAssertEqual(Probe.triggers(of: log, in: function), ["total = clamp(total)", "var total = base"])
        XCTAssertEqual(log.confluentSymbols, ["total"])
    }

    func testTwoChangedDefinitionsOfOneSymbolAreConfluent() throws {
        let old = """
        func run(flag: Bool) -> Int {
            var total = 1
            if flag {
                total = 2
            }
            return total
        }
        """
        let new = old.replacingOccurrences(of: "= 1", with: "= 10").replacingOccurrences(of: "= 2", with: "= 20")
        let function = try Probe.function(old, new)

        let result = try Probe.node("return total", in: function)
        XCTAssertEqual(result.causality.map(\.mechanism), [.definitionChanged, .definitionChanged])
        XCTAssertEqual(result.confluentSymbols, ["total"])
    }

    func testEachDataEdgeStateNamesItsMechanism() {
        XCTAssertEqual(MatchedFlowDeltaBuilder.dataMechanism(of: .retained), .definitionChanged)
        XCTAssertEqual(MatchedFlowDeltaBuilder.dataMechanism(of: .added), .dependencyAdded)
        XCTAssertEqual(MatchedFlowDeltaBuilder.dataMechanism(of: .removed), .dependencyRemoved)
        XCTAssertEqual(MatchedFlowDeltaBuilder.dataMechanism(of: .modified), .dependencyChanged)
    }

    func testNoisyDefinitionAffectsNothingEvenThroughChangedEdges() {
        let definition = Self.node("def", state: .modified, noise: .formatting)
        let use = Self.node("use", state: .retained)
        let edges = [
            DataFlowEdgeDelta(
                id: StableID(rawValue: "added"),
                old: nil,
                new: DataFlowEdge(symbol: "x", definition: StableID(rawValue: "def"), use: StableID(rawValue: "use")),
                state: .added
            )
        ]

        let quiet = MatchedFlowDeltaBuilder().applyingDataCausality(edges, to: [definition, use])
        XCTAssertEqual(quiet.map(\.state), [.modified, .retained])

        let loud = MatchedFlowDeltaBuilder().applyingDataCausality(
            edges,
            to: [Self.node("def", state: .modified), use]
        )
        XCTAssertEqual(loud.map(\.state), [.modified, .affected])
        XCTAssertEqual(loud[1].causality.map(\.mechanism), [.dependencyAdded])
    }

    // MARK: Overwritten definitions

    func testDefinitionReplacedBeforeAnyUseNamesItsReplacement() throws {
        let old = """
        func run(seed: Int) -> Int {
            var total = compute(seed)
            total = 5
            return total
        }
        """
        let function = try Probe.function(old, old.replacingOccurrences(of: "total = 5", with: "total = 6"))

        let replaced = try Probe.node("var total = compute(seed)", in: function)
        let replacement = try Probe.node("total = 6", in: function)
        XCTAssertEqual(
            replaced.overwrittenDefinitions,
            [OverwrittenDefinition(symbol: "total", overwrittenBy: [replacement.id])]
        )
        XCTAssertNil(replacement.overwrittenDefinitions)
        XCTAssertTrue(function.nodes.filter { $0.id != replaced.id }.allSatisfy { $0.overwrittenDefinitions == nil })
    }

    func testDefinitionReadBeforeItIsReplacedIsNotOverwritten() throws {
        let old = """
        func run(seed: Int) -> Int {
            var total = seed
            total += 2
            return total
        }
        """
        let function = try Probe.function(old, old.replacingOccurrences(of: "+= 2", with: "+= 3"))

        XCTAssertTrue(function.nodes.allSatisfy { $0.overwrittenDefinitions == nil })
    }

    func testRemovedDefinitionReadsItsReplacementFromTheOldGraph() throws {
        let old = """
        def run():
            x = 1
            x = 2
            return x
        """
        let new = old.replacingOccurrences(of: "    x = 1\n", with: "")
        let function = try Probe.function(old, new, path: "run.py", language: .python)

        let removed = try XCTUnwrap(function.nodes.first { $0.state == .removed && $0.old?.label == "x = 1" })
        let replacement = try Probe.node("x = 2", in: function)
        XCTAssertEqual(
            removed.overwrittenDefinitions,
            [OverwrittenDefinition(symbol: "x", overwrittenBy: [replacement.id])]
        )
    }

    // MARK: Helpers

    private static func node(_ name: String, state: DeltaState, noise: FlowNoiseLevel? = nil) -> FlowNodeDelta {
        let flow = FlowNode(id: StableID(rawValue: name), kind: .basicBlock, label: name, sourceOrder: 0)
        return FlowNodeDelta(
            id: StableID(rawValue: "delta:\(name)"),
            old: flow,
            new: flow,
            state: state,
            noise: noise
        )
    }
}
