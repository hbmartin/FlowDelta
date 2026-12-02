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

    func testReformattedDefinitionStillCarriesAnEdgeAChangeElsewhereAdded() throws {
        let function = try Probe.function(
            Self.total(spaced: false, guarded: false),
            Self.total(spaced: true, guarded: true)
        )

        let initial = try Probe.node("var total = 0", in: function)
        XCTAssertEqual(initial.state, .modified)
        XCTAssertNotNil(initial.noise)
        // `total = base` no longer always replaces the initial value, so `log(total)` can now log 0.
        let log = try Probe.node("log(total)", in: function)
        XCTAssertEqual(log.state, .affected)
        XCTAssertEqual(log.causality.map(\.mechanism), [.dependencyAdded])
        XCTAssertEqual(Probe.triggers(of: log, in: function), ["var total = 0"])
    }

    func testReformattedDefinitionStillCarriesAnEdgeAChangeElsewhereRemoved() throws {
        let function = try Probe.function(
            Self.total(spaced: false, guarded: true),
            Self.total(spaced: true, guarded: false)
        )

        let log = try Probe.node("log(total)", in: function)
        XCTAssertEqual(log.causality.map(\.mechanism), [.dependencyRemoved])
        XCTAssertEqual(Probe.triggers(of: log, in: function), ["var total = 0"])
    }

    func testReformattedDefinitionAloneAffectsNothing() throws {
        let function = try Probe.function(
            Self.total(spaced: false, guarded: false),
            Self.total(spaced: true, guarded: false)
                .replacingOccurrences(of: "return total", with: "return total + 0")
        )

        XCTAssertEqual(Probe.affected(function), [])
    }

    func testRewrittenDefinitionAffectsNothingDownstream() throws {
        let old = """
        func accumulate(base: Int, step: Int) -> Int {
            var total = base
            total = total + step
            log(total)
            return total
        }
        """
        let function = try Probe.function(
            old,
            old.replacingOccurrences(of: "total = total + step", with: "total += step")
        )

        XCTAssertEqual(try Probe.node("total += step", in: function).noise, .rewrite)
        XCTAssertEqual(Probe.affected(function), [])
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

    /// A total that starts at 0 and is set to `base`, always or only when `useBase` holds.
    static func total(spaced: Bool, guarded: Bool) -> String {
        let assignment = guarded ? "if useBase {\n        total = base\n    }" : "total = base"
        return """
        func run(base: Int, useBase: Bool) -> Int {
            var total\(spaced ? " = " : "=")0
            \(assignment)
            log(total)
            return total
        }
        """
    }
}
