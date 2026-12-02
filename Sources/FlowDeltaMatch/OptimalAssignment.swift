/// Optimal one-to-one assignment by the Kuhn–Munkres (Hungarian) method, in O(n³) for an n×n problem.
///
/// Results depend only on the matrix. Among assignments of equal total cost, the one whose pairs are closest in
/// index (the smallest sum of `|row − column|`) wins, and the method's fixed scan order, which prefers the lower
/// column, settles any tie left.
package enum OptimalAssignment {
    /// The column assigned to each row in a minimum-cost assignment of a rectangular matrix, which pairs
    /// `min(rows, columns)` rows. Rows left over when there are more rows than columns get nil.
    package static func minimumCostAssignment(_ costs: [[Int]]) -> [Int?] {
        let rows = costs.count
        let columns = costs.first?.count ?? 0
        precondition(costs.allSatisfy { $0.count == columns }, "Every row needs the same number of columns.")
        guard rows > 0, columns > 0 else { return Array(repeating: nil, count: rows) }
        let size = max(rows, columns)
        let scale = tieBreakScale(size: size, magnitude: costs.joined().map(\.magnitude).max() ?? 0)
        // Padding cells cost nothing, so they choose which rows or columns stay unassigned.
        let square = (0 ..< size).map { row in
            (0 ..< size).map { column in
                row < rows && column < columns
                    ? costs[row][column] * scale + (scale > 1 ? abs(row - column) : 0)
                    : 0
            }
        }
        let assignment = solveSquare(square)
        return (0 ..< rows).map { row in assignment[row] < columns ? assignment[row] : nil }
    }

    /// The pairs of a maximum-weight matching, by row. A nil or non-positive weight forbids its pair, so a row can
    /// stay unmatched; a matching that pairs more rows wins only when its total weight is higher.
    package static func maximumWeightPairs(_ weights: [[Int?]]) -> [(row: Int, column: Int)] {
        let rows = weights.count
        let columns = weights.first?.count ?? 0
        precondition(weights.allSatisfy { $0.count == columns }, "Every row needs the same number of columns.")
        let heaviest = weights.joined().compactMap(\.self).max() ?? 0
        guard rows > 0, columns > 0, heaviest > 0 else { return [] }
        let size = max(rows, columns)
        // Leaving a row unmatched costs as much as the worst allowed pair would, plus one.
        let unmatched = heaviest + 1
        let scale = tieBreakScale(size: size, magnitude: UInt(unmatched))
        let square = (0 ..< size).map { row in
            (0 ..< size).map { column in
                guard row < rows, column < columns, let weight = weights[row][column], weight > 0 else {
                    return unmatched * scale
                }
                return (unmatched - weight) * scale + (scale > 1 ? abs(row - column) : 0)
            }
        }
        let assignment = solveSquare(square)
        return (0 ..< rows).compactMap { row in
            let column = assignment[row]
            guard column < columns, let weight = weights[row][column], weight > 0 else { return nil }
            return (row, column)
        }
    }

    /// The factor that keeps the index-distance tie-break below one unit of cost, or 1 when scaling would overflow.
    private static func tieBreakScale(size: Int, magnitude: UInt) -> Int {
        // The distances of one assignment sum to at most size × (size − 1).
        let scale = size * size + 1
        let bound = Int(clamping: magnitude)
        guard bound < Int.max / 4 else { return 1 }
        let (scaled, overflow) = (bound + 1).multipliedReportingOverflow(by: scale)
        guard !overflow else { return 1 }
        let (total, totalOverflow) = scaled.multipliedReportingOverflow(by: size + 1)
        return totalOverflow || total > Int.max / 4 ? 1 : scale
    }

    /// The column of each row in a minimum-cost assignment of a square matrix, using row and column potentials and
    /// shortest augmenting paths.
    private static func solveSquare(_ costs: [[Int]]) -> [Int] {
        let size = costs.count
        var state = HungarianState(size: size)
        for row in 1 ... size {
            state.addRow(row, costs: costs)
        }
        var assignment = Array(repeating: 0, count: size)
        for column in 1 ... size where state.rowOfColumn[column] != 0 {
            assignment[state.rowOfColumn[column] - 1] = column - 1
        }
        return assignment
    }
}

/// Potentials and the partial matching, 1-based, with index 0 as the virtual column that starts each search.
private struct HungarianState {
    private static let infinity = Int.max / 4

    var rowPotential: [Int]
    var columnPotential: [Int]
    var rowOfColumn: [Int]
    private var previousColumn: [Int]

    init(size: Int) {
        rowPotential = Array(repeating: 0, count: size + 1)
        columnPotential = Array(repeating: 0, count: size + 1)
        rowOfColumn = Array(repeating: 0, count: size + 1)
        previousColumn = Array(repeating: 0, count: size + 1)
    }

    /// Adds `row` to the matching along a shortest augmenting path.
    mutating func addRow(_ row: Int, costs: [[Int]]) {
        let size = costs.count
        rowOfColumn[0] = row
        var column = 0
        var slack = Array(repeating: Self.infinity, count: size + 1)
        var visited = Array(repeating: false, count: size + 1)
        repeat {
            visited[column] = true
            let next = relax(from: column, costs: costs, slack: &slack, visited: visited)
            column = next
        } while rowOfColumn[column] != 0
        repeat {
            let previous = previousColumn[column]
            rowOfColumn[column] = rowOfColumn[previous]
            column = previous
        } while column != 0
    }

    /// Tightens the slack of the unvisited columns from `column`'s row, moves the potentials by the smallest
    /// slack, and returns the column that reached it (the lowest such column on a tie).
    private mutating func relax(from column: Int, costs: [[Int]], slack: inout [Int], visited: [Bool]) -> Int {
        let size = costs.count
        let row = rowOfColumn[column]
        var delta = Self.infinity
        var nextColumn = 0
        for candidate in 1 ... size where !visited[candidate] {
            let reduced = costs[row - 1][candidate - 1] - rowPotential[row] - columnPotential[candidate]
            if reduced < slack[candidate] {
                slack[candidate] = reduced
                previousColumn[candidate] = column
            }
            if slack[candidate] < delta {
                delta = slack[candidate]
                nextColumn = candidate
            }
        }
        for index in 0 ... size {
            if visited[index] {
                rowPotential[rowOfColumn[index]] += delta
                columnPotential[index] -= delta
            } else {
                slack[index] -= delta
            }
        }
        return nextColumn
    }
}
