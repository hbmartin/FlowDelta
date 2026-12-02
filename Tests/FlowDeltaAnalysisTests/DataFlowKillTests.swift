import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaFlow
import XCTest

/// `DataFlowGraph.kills`: which definitions of a local a later definite definition replaces.
final class DataFlowKillTests: XCTestCase {
    func testLaterDefinitionsKillTheLocalDefinitionsThatReachThem() throws {
        let kills = try kills(path: "run.swift", language: .swift, text: """
        func run(seed: Int, flag: Bool) -> Int {
            var total = seed
            if flag { total = 1 }
            total += 2
            count = 3
            count = 4
            return total
        }
        """)
        let expected = [
            Kill("total", "var total = seed", "total = 1"),
            Kill("total", "var total = seed", "total += 2"),
            Kill("total", "total = 1", "total += 2")
        ]
        XCTAssertEqual(kills, expected.sorted(), "`count` is not a local, and a definition never kills itself")
    }

    func testParametersAreLocalsAndPossibleDefinitionsKillNothing() throws {
        let kills = try kills(path: "run.ts", language: .typescript, text: """
        function run(n: number): number {
          let x = 1;
          x = n;
          n = 0;
          return x + n;
        }
        """)
        XCTAssertEqual(kills, [Kill("n", "Entry", "n = 0;"), Kill("x", "let x = 1;", "x = n;")].sorted())

        let swift = try self.kills(path: "run.swift", language: .swift, text: """
        func run() -> Int {
            var total = 0
            mutate(&total)
            total = 5
            return total
        }
        """)
        let expected = [Kill("total", "mutate(&total)", "total = 5"), Kill("total", "var total = 0", "total = 5")]
        XCTAssertEqual(swift, expected.sorted(), "An inout argument may write `total`, so it replaces nothing")
    }

    func testPythonAssignmentsKillButGlobalsDoNot() throws {
        let kills = try kills(path: "run.py", language: .python, text: """
        def run(items):
            global seen
            x = 1
            seen = x
            seen = 2
            x = 2
            return x
        """)
        XCTAssertEqual(kills, [Kill("x", "x = 1", "x = 2")])
    }

    func testKillsAreRecordedEvenWhenEmptyAndAreDeterministic() throws {
        let source = """
        func run(items: [Int]) -> Int {
            var best = 0
            var index = 0
            for item in items where item > best {
                best = item
                index += 1
            }
            return best + index
        }
        """
        let first = try graph(path: "run.swift", language: .swift, text: source)
        let second = try graph(path: "run.swift", language: .swift, text: source)
        XCTAssertEqual(first.data.kills, second.data.kills)
        let kills = try XCTUnwrap(first.data.kills)
        let order = kills.map { [$0.definition.rawValue, $0.killer.rawValue, $0.symbol] }
        XCTAssertEqual(order, order.sorted { $0.lexicographicallyPrecedes($1) })
        XCTAssertFalse(kills.isEmpty)

        let empty = try graph(path: "run.swift", language: .swift, text: "func run() { work() }")
        XCTAssertEqual(empty.data.kills, [])
    }

    func testSwiftDeclarationsWithoutAValueMakeLocals() throws {
        let kills = try kills(path: "run.swift", language: .swift, text: """
        func run(flag: Bool) -> Int {
            var x: Int
            x = 1
            x = 2
            let r: Int
            if flag { r = 10 } else { r = 20 }
            var y: Int, z = 0
            if flag { y = 1 } else { y = 2 }
            y = r + x + z
            return y
        }
        """)
        XCTAssertEqual(kills, [
            Kill("x", "x = 1", "x = 2"),
            Kill("y", "y = 1", "y = r + x + z"),
            Kill("y", "y = 2", "y = r + x + z")
        ].sorted())
    }

    func testGoNamedResultsAreLocals() throws {
        let text = """
        package main

        func run() (err error) {
        \terr = a()
        \terr = b()
        \treturn
        }
        """
        let kills = try kills(path: "run.go", language: .go, text: text)
        XCTAssertEqual(kills, [Kill("err", "Entry", "err = a()"), Kill("err", "err = a()", "err = b()")])

        // Named results are locals even for an entity that does not list them among its parameters.
        let analysis = try SourceAnalyzer().analyze(SourceSnapshot(
            path: "run.go",
            revision: RevisionIdentity("r"),
            language: .go,
            text: text
        ))
        let extracted = try XCTUnwrap(analysis.entities.first { analysis.graphs[$0.id] != nil })
        XCTAssertEqual(extracted.resultNames, ["err"])
        let entity = SourceEntity(
            id: extracted.id,
            kind: extracted.kind,
            name: extracted.name,
            qualifiedName: extracted.qualifiedName,
            path: extracted.path,
            range: extracted.range,
            body: extracted.body,
            parameterNames: [],
            resultNames: extracted.resultNames
        )
        let graph = try SourceControlFlowBuilder().build(for: entity, language: .go)
        let data = try XCTUnwrap(DefUseBuilder().build(for: entity, graph: graph, language: .go))
        let labels = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0.label) })
        XCTAssertEqual(
            try XCTUnwrap(data.kills).map { Kill($0.symbol, labels[$0.definition] ?? "?", labels[$0.killer] ?? "?") },
            [
                Kill("err", "err = a()", "err = b()")
            ]
        )
    }

    // MARK: Helpers

    private struct Kill: Comparable, CustomStringConvertible {
        let symbol: String
        let definition: String
        let killer: String

        init(_ symbol: String, _ definition: String, _ killer: String) {
            self.symbol = symbol
            self.definition = definition
            self.killer = killer
        }

        var description: String {
            "\(symbol): \(definition) → \(killer)"
        }

        static func < (lhs: Kill, rhs: Kill) -> Bool {
            (lhs.symbol, lhs.definition, lhs.killer) < (rhs.symbol, rhs.definition, rhs.killer)
        }
    }

    private func kills(path: String, language: SourceLanguage, text: String) throws -> [Kill] {
        let built = try graph(path: path, language: language, text: text)
        let labels = Dictionary(uniqueKeysWithValues: built.graph.nodes.map { ($0.id, $0.label) })
        return try XCTUnwrap(built.data.kills).map { kill in
            Kill(kill.symbol, labels[kill.definition] ?? "?", labels[kill.killer] ?? "?")
        }.sorted()
    }

    private func graph(
        path: String,
        language: SourceLanguage,
        text: String
    ) throws -> (graph: ControlFlowGraph, data: DataFlowGraph) {
        let analysis = try SourceAnalyzer().analyze(SourceSnapshot(
            path: path,
            revision: RevisionIdentity("r"),
            language: language,
            text: text
        ))
        let entity = try XCTUnwrap(analysis.entities.first { analysis.graphs[$0.id] != nil })
        return try (XCTUnwrap(analysis.graphs[entity.id]), XCTUnwrap(analysis.dataGraphs[entity.id]))
    }
}
