import FlowDeltaMatch
import XCTest

final class OptimalAssignmentTests: XCTestCase {
    func testHungarianIsOptimalAndDeterministic() {
        // A textbook matrix whose unique optimum (cost 5) is not the greedy row-by-row choice.
        XCTAssertEqual(OptimalAssignment.minimumCostAssignment([[4, 1, 3], [2, 0, 5], [3, 2, 2]]), [1, 0, 2])
        XCTAssertEqual(
            OptimalAssignment.minimumCostAssignment([[9, 2, 7, 8], [6, 4, 3, 7], [5, 8, 1, 8], [7, 6, 9, 4]]),
            [1, 0, 2, 3]
        )

        // Ties go to the pairs whose indices are closest, then to the lower index.
        XCTAssertEqual(OptimalAssignment.minimumCostAssignment([[1, 1, 1], [1, 1, 1], [1, 1, 1]]), [0, 1, 2])
        XCTAssertEqual(OptimalAssignment.minimumCostAssignment([[0, 0], [0, 0], [0, 0]]), [0, 1, nil])
        XCTAssertEqual(OptimalAssignment.minimumCostAssignment([[5], [5], [5]]), [0, nil, nil])
        XCTAssertEqual(OptimalAssignment.minimumCostAssignment([[3, 3, 3]]), [0])
        XCTAssertEqual(OptimalAssignment.minimumCostAssignment([[2, 1, 1], [1, 2, 2]]), [1, 0])

        // Rectangular in both directions, and negative costs.
        XCTAssertEqual(OptimalAssignment.minimumCostAssignment([[7, 1, 9, 3], [2, 8, 4, 6]]), [1, 0])
        XCTAssertEqual(OptimalAssignment.minimumCostAssignment([[7, 2], [1, 8], [9, 4], [3, 6]]), [1, 0, nil, nil])
        XCTAssertEqual(OptimalAssignment.minimumCostAssignment([[-5, 0], [0, -5]]), [0, 1])
        // Costs too large to scale for the tie-break still solve exactly.
        XCTAssertEqual(OptimalAssignment.minimumCostAssignment([[Int.max / 8, 0], [0, Int.max / 8]]), [1, 0])
        XCTAssertEqual(OptimalAssignment.minimumCostAssignment([]), [])
        XCTAssertEqual(OptimalAssignment.minimumCostAssignment([[], []]), [nil, nil])

        var generator = AssignmentGenerator(seed: 42)
        for size in 1 ... 6 {
            for columns in [size, size + 1, max(1, size - 1)] {
                let costs = (0 ..< size).map { _ in (0 ..< columns).map { _ in Int(generator.next() % 7) } }
                let assignment = OptimalAssignment.minimumCostAssignment(costs)
                XCTAssertEqual(total(costs, assignment), bruteForceMinimum(costs), "\(costs)")
                XCTAssertEqual(assignment.compactMap(\.self).count, min(size, columns))
                XCTAssertEqual(Set(assignment.compactMap(\.self)).count, min(size, columns))
                XCTAssertEqual(OptimalAssignment.minimumCostAssignment(costs), assignment)
            }
        }
    }

    func testMaximumWeightPairsSkipForbiddenPairsAndPreferTotalWeight() {
        // Greedy would take (0, 0) for 9 and leave row 1 unmatched; the optimum pairs both rows for 16.
        let weights: [[Int?]] = [[9, 8], [8, nil]]
        XCTAssertEqual(pairs(OptimalAssignment.maximumWeightPairs(weights)), [[0, 1], [1, 0]])

        // A row whose every pair is forbidden or worthless stays unmatched.
        XCTAssertEqual(pairs(OptimalAssignment.maximumWeightPairs([[nil, 0], [3, 4]])), [[1, 1]])
        XCTAssertEqual(pairs(OptimalAssignment.maximumWeightPairs([[nil, nil]])), [])
        XCTAssertEqual(pairs(OptimalAssignment.maximumWeightPairs([])), [])

        // Equal weights keep source order.
        XCTAssertEqual(
            pairs(OptimalAssignment.maximumWeightPairs([[5, 5, 5], [5, 5, 5]])),
            [[0, 0], [1, 1]]
        )
        XCTAssertEqual(pairs(OptimalAssignment.maximumWeightPairs([[4], [4], [4]])), [[0, 0]])
    }

    private func pairs(_ assignment: [(row: Int, column: Int)]) -> [[Int]] {
        assignment.map { [$0.row, $0.column] }
    }

    private func total(_ costs: [[Int]], _ assignment: [Int?]) -> Int {
        assignment.enumerated().reduce(0) { sum, entry in
            entry.element.map { sum + costs[entry.offset][$0] } ?? sum
        }
    }

    private func bruteForceMinimum(_ costs: [[Int]]) -> Int {
        let columns = costs.first?.count ?? 0
        func search(_ row: Int, _ used: Set<Int>) -> Int {
            guard row < costs.count else { return 0 }
            let remainingRows = costs.count - row
            let freeColumns = columns - used.count
            var best = Int.max
            if remainingRows > freeColumns {
                best = search(row + 1, used)
            }
            for column in 0 ..< columns where !used.contains(column) {
                best = min(best, costs[row][column] + search(row + 1, used.union([column])))
            }
            return best
        }
        return search(0, [])
    }
}

private struct AssignmentGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 33
    }
}
