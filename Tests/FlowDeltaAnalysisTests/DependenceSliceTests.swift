import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// `FunctionFlowDelta.dependenceSlice`: control dependence and data edges, nearest first and bounded.
final class DependenceSliceTests: XCTestCase {
    typealias Probe = CausalityProbe

    func testForwardSliceFollowsDecisionsThenUses() throws {
        let function = try Self.admit()
        let condition = try Probe.node("if queue.count <= capacity", in: function)

        let slice = function.dependenceSlice(from: condition.id)

        XCTAssertEqual(try Self.groups(of: slice, sizes: [1, 2, 2], in: function), [
            ["if queue.count <= capacity"],
            ["admitted = true", "queue.push(job)"],
            ["audit(job, admitted)", "return admitted"]
        ])
    }

    func testBackwardSliceFollowsDefinitionsThenDecisions() throws {
        let function = try Self.admit()
        let result = try Probe.node("return admitted", in: function)

        let slice = function.dependenceSlice(from: result.id, direction: .backward)

        XCTAssertEqual(try Self.groups(of: slice, sizes: [1, 2, 1], in: function), [
            ["return admitted"],
            ["admitted = true", "var admitted = false"],
            ["if queue.count <= capacity"]
        ])
    }

    func testStatementsThatRunEitherWayAreNotInAForwardSlice() throws {
        let function = try Self.admit()
        let condition = try Probe.node("if queue.count <= capacity", in: function)
        let unrelated = try Probe.node("log(job)", in: function)

        XCTAssertFalse(function.dependenceSlice(from: condition.id).contains(unrelated.id))
    }

    func testLimitKeepsTheNearestNodesInIDOrder() throws {
        let function = try Self.admit()
        let condition = try Probe.node("if queue.count <= capacity", in: function)
        let full = function.dependenceSlice(from: condition.id)

        XCTAssertEqual(function.dependenceSlice(from: condition.id, limit: 2), Array(full.prefix(2)))
        XCTAssertEqual(function.dependenceSlice(from: condition.id, limit: 2)[1], full[1 ... 2].min())
        XCTAssertEqual(function.dependenceSlice(from: condition.id, limit: 0), [])
    }

    func testUnknownNodeHasAnEmptySlice() throws {
        XCTAssertEqual(try Self.admit().dependenceSlice(from: StableID(rawValue: "missing")), [])
    }

    func testRemovedStatementsSliceThroughTheOldGraph() throws {
        let function = try Probe.function("""
        func run(flag: Bool) -> Int {
            var total = 0
            if flag {
                total = 1
            }
            return total
        }
        """, """
        func run(flag: Bool) -> Int {
            var total = 0
            return total
        }
        """)
        let condition = try XCTUnwrap(function.nodes.first { $0.state == .removed && $0.old?.kind == .condition })
        let result = try Probe.node("return total", in: function)

        let slice = function.dependenceSlice(from: condition.id)

        XCTAssertEqual(slice.count, 3)
        XCTAssertEqual(slice.last, result.id)
    }

    // MARK: Helpers

    static func admit() throws -> FunctionFlowDelta {
        let old = """
        func admit(queue: Queue, job: Job, capacity: Int) -> Bool {
            var admitted = false
            if queue.count < capacity {
                queue.push(job)
                admitted = true
            }
            log(job)
            audit(job, admitted)
            return admitted
        }
        """
        return try Probe.function(old, old.replacingOccurrences(of: "< capacity", with: "<= capacity"))
    }

    /// The slice's labels in consecutive groups of `sizes`, each sorted; fails unless each group is in ID order.
    static func groups(of slice: [StableID], sizes: [Int], in function: FunctionFlowDelta) throws -> [[String]] {
        XCTAssertEqual(slice.count, sizes.reduce(0, +))
        let byID = Dictionary(uniqueKeysWithValues: function.nodes.map { ($0.id, $0) })
        var remaining = slice[...]
        return try sizes.map { size in
            let ids = Array(remaining.prefix(size))
            remaining = remaining.dropFirst(size)
            XCTAssertEqual(ids, ids.sorted())
            return try ids.map { try Probe.label(of: XCTUnwrap(byID[$0])) }.sorted()
        }
    }
}
