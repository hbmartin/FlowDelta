/// Depth-first traversals over graphs whose nodes are positions and whose successors are listed per node.
enum GraphTraversal {
    /// The nodes reachable from `roots` in reverse postorder, visiting roots and successors in list order.
    static func reversePostorder(from roots: [Int], successors: [[Int]]) -> [Int] {
        postorder(from: roots, successors: successors).reversed()
    }

    /// The nodes reachable from `roots` in postorder, visiting roots and successors in list order.
    static func postorder(from roots: [Int], successors: [[Int]]) -> [Int] {
        var visited = [Bool](repeating: false, count: successors.count)
        var order: [Int] = []
        order.reserveCapacity(successors.count)
        var stack: [(node: Int, next: Int)] = []
        for root in roots where !visited[root] {
            visited[root] = true
            stack.append((root, 0))
            while let top = stack.last {
                let list = successors[top.node]
                if top.next < list.count {
                    stack[stack.count - 1].next += 1
                    let child = list[top.next]
                    if !visited[child] {
                        visited[child] = true
                        stack.append((child, 0))
                    }
                } else {
                    order.append(top.node)
                    stack.removeLast()
                }
            }
        }
        return order
    }

    /// Which nodes are reachable from `roots`.
    static func reach(from roots: [Int], successors: [[Int]]) -> [Bool] {
        var visited = [Bool](repeating: false, count: successors.count)
        mark(from: roots, successors: successors, visited: &visited)
        return visited
    }

    /// Marks every node reachable from `roots` that is not already marked, without passing through marked nodes.
    static func mark(from roots: [Int], successors: [[Int]], visited: inout [Bool]) {
        var pending: [Int] = []
        for root in roots where !visited[root] {
            visited[root] = true
            pending.append(root)
        }
        while let current = pending.popLast() {
            for next in successors[current] where !visited[next] {
                visited[next] = true
                pending.append(next)
            }
        }
    }
}

/// A binary min-heap of positions, so a traversal can always take the earliest ready node in graph order.
struct PositionHeap {
    private var items: [Int] = []

    var isEmpty: Bool {
        items.isEmpty
    }

    mutating func push(_ value: Int) {
        items.append(value)
        var child = items.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            guard items[child] < items[parent] else { break }
            items.swapAt(child, parent)
            child = parent
        }
    }

    mutating func pop() -> Int? {
        guard let first = items.first else { return nil }
        let last = items.removeLast()
        guard !items.isEmpty else { return first }
        items[0] = last
        var parent = 0
        while true {
            let left = 2 * parent + 1
            let right = left + 1
            var smallest = parent
            if left < items.count, items[left] < items[smallest] {
                smallest = left
            }
            if right < items.count, items[right] < items[smallest] {
                smallest = right
            }
            guard smallest != parent else { break }
            items.swapAt(parent, smallest)
            parent = smallest
        }
        return first
    }
}
