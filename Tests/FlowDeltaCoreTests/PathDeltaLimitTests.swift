@testable import FlowDeltaCore
import XCTest

/// Path deltas stay bounded and deterministic: limits truncate in search order, shuffled inputs give the same
/// output, and large graphs count and search quickly.
final class PathDeltaLimitTests: XCTestCase {
    private typealias Fixture = PathFixture

    /// `switch value` with `count` cases, each returning.
    private func fanOut(_ count: Int) -> Fixture.Graph {
        let cases = (0 ..< count).map { "c\($0)" }
        return Fixture.Graph(
            names: ["entry", "s"] + cases + ["exit", "error"],
            edges: [Fixture.edge("entry", "s", .fallthrough)]
                + cases.enumerated().map { Fixture.edge("s", $1, .switchCase, "case \($0)") }
                + cases.map { Fixture.edge($0, "exit", .returnFlow) },
            labels: ["s": "switch value"]
        )
    }

    func testSwitchFanOutOverTheLimitKeepsTheFirstCasesInSourceOrder() {
        let graph = fanOut(100)
        let function = Fixture.function(old: graph, new: graph, modified: Set((0 ..< 100).map { "c\($0)" }))

        let delta = FlowPathDelta(function: function)

        XCTAssertEqual(delta.paths.count, 64)
        XCTAssertEqual(Set(delta.paths.map(\.kind)), [.modified])
        XCTAssertEqual(delta.paths.map(\.signature.described), (0 ..< 64).map { ["s:case \($0)"] })
        XCTAssertTrue(delta.truncated)
        XCTAssertEqual(delta.diagnostics.map(\.code), [.resourceLimit])
        XCTAssertEqual(delta.diagnostics.first?.message, "shippingTotal(_:) lists the first 64 of 100 changed paths.")
        XCTAssertEqual(delta.pathCounts, FlowPathCounts(old: 100, new: 100))
        XCTAssertEqual(Set(delta.paths.map(\.id)).count, 64, "IDs are distinct")
        for seed in [1, 2, 3] as [UInt64] {
            XCTAssertEqual(FlowPathDelta(function: Fixture.shuffled(function, seed: seed)), delta)
        }
    }

    func testOptionsLowerTheLimits() {
        let graph = fanOut(10)
        let function = Fixture.function(old: graph, new: graph, modified: Set((0 ..< 10).map { "c\($0)" }))

        let capped = FlowPathDelta(function: function, options: FlowPathOptions(maximumPathChanges: 3))
        XCTAssertEqual(capped.paths.map(\.signature.described), [["s:case 0"], ["s:case 1"], ["s:case 2"]])
        XCTAssertTrue(capped.truncated)

        // Each case path is three steps. The old graph gets half of 10 steps and finds two paths; the new graph
        // gets the rest, also finds two, and the search stops at its limit.
        let stepped = FlowPathDelta(function: function, options: FlowPathOptions(maximumSearchSteps: 10))
        XCTAssertEqual(stepped.paths.map(\.signature.described), [["s:case 0"], ["s:case 1"]])
        XCTAssertTrue(stepped.truncated)
        XCTAssertEqual(stepped.diagnostics.map(\.code), [.resourceLimit])
        XCTAssertTrue(stepped.diagnostics.first?.message.contains("stopped after 10 steps") == true)

        let unlimited = FlowPathDelta(function: function)
        XCTAssertEqual(unlimited.paths.count, 10)
        XCTAssertFalse(unlimited.truncated)
    }

    func testShuffledNodesAndEdgesGiveTheSameDelta() throws {
        let old = Fixture.Graph(
            names: ["entry", "a", "h", "i", "p", "q", "r", "exit", "error"],
            edges: [
                Fixture.edge("entry", "a", .fallthrough),
                Fixture.edge("a", "h", .fallthrough),
                Fixture.edge("h", "i", .conditionTrue, "next"),
                Fixture.edge("h", "r", .conditionFalse, "done"),
                Fixture.edge("i", "p", .conditionTrue, "true"),
                Fixture.edge("i", "q", .conditionFalse, "false"),
                Fixture.edge("p", "h", .loopBack, "repeat"),
                Fixture.edge("q", "h", .loopBack, "repeat"),
                Fixture.edge("r", "exit", .returnFlow)
            ]
        )
        var new = old
        new.names.insert(contentsOf: ["g", "r0"], at: 1)
        new.edges[0] = Fixture.edge("entry", "g", .fallthrough)
        new.edges += [
            Fixture.edge("g", "a", .conditionTrue, "passes"),
            Fixture.edge("g", "r0", .conditionFalse, "else"),
            Fixture.edge("r0", "exit", .returnFlow)
        ]
        let function = Fixture.function(old: old, new: new, modified: ["i", "q"])
        let delta = FlowPathDelta(function: function)
        XCTAssertEqual(delta.count(of: .added), 1)
        XCTAssertEqual(delta.count(of: .modified), 5)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let expected = try encoder.encode(delta)
        for seed in 1 ... 8 as ClosedRange<UInt64> {
            let shuffled = FlowPathDelta(function: Fixture.shuffled(function, seed: seed))
            XCTAssertEqual(try encoder.encode(shuffled), expected, "Seed \(seed)")
        }
    }

    /// A straight line of `nodeCount` nodes in which `diamonds` statements each branch into two blocks that rejoin.
    private func ladder(nodeCount: Int, diamonds: Int) -> Fixture.Graph {
        var names = ["entry"]
        var edges: [Fixture.Edge] = []
        var last = "entry"
        let spacing = (nodeCount - 3) / diamonds
        var counter = 0
        func next() -> String {
            counter += 1
            names.append("n\(counter)")
            return "n\(counter)"
        }
        for _ in 0 ..< diamonds {
            let decision = next()
            let left = next()
            let right = next()
            let join = next()
            edges += [
                Fixture.edge(last, decision, .fallthrough),
                Fixture.edge(decision, left, .conditionTrue),
                Fixture.edge(decision, right, .conditionFalse),
                Fixture.edge(left, join, .fallthrough),
                Fixture.edge(right, join, .fallthrough)
            ]
            last = join
            for _ in 4 ..< spacing {
                let block = next()
                edges.append(Fixture.edge(last, block, .fallthrough))
                last = block
            }
        }
        while names.count < nodeCount - 2 {
            let block = next()
            edges.append(Fixture.edge(last, block, .fallthrough))
            last = block
        }
        edges.append(Fixture.edge(last, "exit", .returnFlow))
        return Fixture.Graph(names: names + ["exit", "error"], edges: edges)
    }

    func testLadderOfFortyDiamondsCountsAndSearchesWithinLimits() {
        let graph = ladder(nodeCount: 5000, diamonds: 40)
        XCTAssertEqual(graph.names.count, 5000)
        let function = Fixture.function(old: graph, new: graph, modified: ["n1"])

        let clock = ContinuousClock()
        var delta = FlowPathDelta(function: function)
        var elapsed = Duration.seconds(60)
        for _ in 0 ..< 3 {
            elapsed = min(elapsed, clock.measure { delta = FlowPathDelta(function: function) })
        }

        XCTAssertEqual(delta.pathCounts, FlowPathCounts(old: 1 << 40, new: 1 << 40))
        XCTAssertTrue(delta.truncated)
        XCTAssertEqual(delta.diagnostics.map(\.code), [.resourceLimit])
        XCTAssertFalse(delta.paths.isEmpty)
        XCTAssertLessThanOrEqual(delta.paths.count, 64)
        XCTAssertEqual(Set(delta.paths.map(\.kind)), [.modified])
        XCTAssertLessThan(elapsed, .milliseconds(500), "Counting and searching 5,000 nodes took \(elapsed)")
    }

    func testCountsSaturateInsteadOfOverflowing() {
        let graph = ladder(nodeCount: 600, diamonds: 70)
        let delta = FlowPathDelta(function: Fixture.function(old: graph, new: graph))

        XCTAssertEqual(delta.pathCounts, FlowPathCounts(old: Int.max, new: Int.max))
        XCTAssertEqual(delta.paths, [])
    }
}
