/// A plan's slices, the edges between them and their landing order.
struct StackGraph {
    struct Slice {
        /// Unit indices in position order.
        let units: [Int]
        let id: StableID
        let kind: FlowConcernKind
        let title: String
        let position: StackPosition
        /// The required dependencies between the slice's units.
        let cycle: [FlowStackDependency]
    }

    /// Slices in the order of their first unit.
    let slices: [Slice]
    /// The slice of each unit.
    let sliceOfUnit: [Int]
    /// The slice of each changed entity.
    let sliceOfEntity: [StableID: Int]
    /// The slice of each changed file without changed entities, by path.
    let sliceOfFile: [String: Int]
    /// Slice indices in landing order.
    let order: [Int]
    /// The landing position of each slice.
    let landing: [Int]
    /// Edges by the landing position of `earlier`, then of `later`.
    let edges: [FlowStackEdge]

    init(units: [StackUnit], dependencies: [FlowStackDependency]) {
        var unitOfEntity: [StableID: Int] = [:]
        var sliceOfFile: [String: Int] = [:]
        for (unit, value) in units.enumerated() {
            for member in value.members {
                unitOfEntity[member] = unit
            }
        }
        let linked = dependencies.compactMap { dependency -> UnitDependency? in
            guard let earlier = unitOfEntity[dependency.prerequisite], let later = unitOfEntity[dependency.dependent],
                  earlier != later
            else { return nil }
            return UnitDependency(earlier: earlier, later: later, dependency: dependency)
        }
        var required = [Set<Int>](repeating: [], count: units.count)
        for link in linked where link.dependency.strength == .required {
            required[link.earlier].insert(link.later)
        }
        let components = Self.stronglyConnectedComponents(successors: required.map { $0.sorted() })
        var sliceOfUnit = [Int](repeating: 0, count: units.count)
        for (slice, component) in components.enumerated() {
            for unit in component {
                sliceOfUnit[unit] = slice
                if let path = units[unit].filePath {
                    sliceOfFile[path] = slice
                }
            }
        }
        var cycles = [[FlowStackDependency]](repeating: [], count: components.count)
        var pairs: [SlicePair: [FlowStackDependency]] = [:]
        for link in linked {
            let (earlier, later) = (sliceOfUnit[link.earlier], sliceOfUnit[link.later])
            if earlier != later {
                pairs[SlicePair(earlier: earlier, later: later), default: []].append(link.dependency)
            } else if link.dependency.strength == .required {
                cycles[earlier].append(link.dependency)
            }
        }
        let slices = components.enumerated().map { slice, component in
            Self.slice(units: component, of: units, cycle: cycles[slice])
        }
        let ordering = Self.landingOrder(slices: slices, pairs: pairs)
        let landing = ordering.landing
        self.slices = slices
        self.sliceOfUnit = sliceOfUnit
        self.sliceOfFile = sliceOfFile
        sliceOfEntity = unitOfEntity.mapValues { sliceOfUnit[$0] }
        order = ordering.order
        self.landing = landing
        edges = pairs.keys.sorted { lhs, rhs in
            (landing[lhs.earlier], landing[lhs.later]) < (landing[rhs.earlier], landing[rhs.later])
        }.map { pair in
            let dependencies = (pairs[pair] ?? []).sorted(by: FlowStackDependency.precedes)
            return FlowStackEdge(
                earlier: slices[pair.earlier].id,
                later: slices[pair.later].id,
                strength: dependencies.contains { $0.strength == .required } ? .required : .preferred,
                dependencies: dependencies,
                isHonored: landing[pair.earlier] < landing[pair.later]
            )
        }
    }

    private struct UnitDependency {
        let earlier: Int
        let later: Int
        let dependency: FlowStackDependency
    }

    private struct SlicePair: Hashable {
        let earlier: Int
        let later: Int
    }

    private static func slice(units indices: [Int], of units: [StackUnit], cycle: [FlowStackDependency]) -> Slice {
        let parts = indices.map { units[$0] }
        let id = parts.count == 1
            ? parts[0].id
            : StableID(namespace: "stack-slice", components: parts.map(\.id.rawValue).sorted())
        return Slice(
            units: indices,
            id: id,
            kind: parts.map(\.kind).max { $0.stackRank < $1.stackRank } ?? .behavioral,
            title: parts.map(\.title).joined(separator: " + "),
            position: parts.map(\.position).min() ?? parts[0].position,
            cycle: parts.count == 1 ? [] : cycle.sorted(by: FlowStackDependency.precedes)
        )
    }

    /// Kahn's algorithm over the required edges and the preferred edges that keep the graph acyclic, taking the ready
    /// slice that lands first by kind, position and ID.
    private static func landingOrder(
        slices: [Slice],
        pairs: [SlicePair: [FlowStackDependency]]
    ) -> (order: [Int], landing: [Int]) {
        func precedes(_ lhs: Int, _ rhs: Int) -> Bool {
            let (left, right) = (slices[lhs], slices[rhs])
            return (left.kind.stackRank, left.position, left.id) < (right.kind.stackRank, right.position, right.id)
        }
        var successors = [Set<Int>](repeating: [], count: slices.count)
        var preferred: [SlicePair] = []
        for (pair, dependencies) in pairs {
            if dependencies.contains(where: { $0.strength == .required }) {
                successors[pair.earlier].insert(pair.later)
            } else {
                preferred.append(pair)
            }
        }
        preferred.sort { lhs, rhs in
            lhs.earlier == rhs.earlier ? precedes(lhs.later, rhs.later) : precedes(lhs.earlier, rhs.earlier)
        }
        for pair in preferred where !reaches(from: pair.later, to: pair.earlier, successors: successors) {
            successors[pair.earlier].insert(pair.later)
        }
        let order = topologicalOrder(successors: successors.map { $0.sorted() }, precedes: precedes)
        var landing = [Int](repeating: 0, count: slices.count)
        for (position, slice) in order.enumerated() {
            landing[slice] = position
        }
        return (order, landing)
    }

    /// Tarjan's strongly connected components, each sorted, in the order of their smallest node.
    static func stronglyConnectedComponents(successors: [[Int]]) -> [[Int]] {
        var discovery = [Int?](repeating: nil, count: successors.count)
        var lowLink = [Int](repeating: 0, count: successors.count)
        var onStack = [Bool](repeating: false, count: successors.count)
        var stack: [Int] = []
        var components: [[Int]] = []
        var next = 0
        func visit(_ node: Int) {
            discovery[node] = next
            lowLink[node] = next
            next += 1
            stack.append(node)
            onStack[node] = true
        }
        for root in successors.indices where discovery[root] == nil {
            visit(root)
            var work: [(node: Int, edge: Int)] = [(root, 0)]
            while let frame = work.last {
                let node = frame.node
                if frame.edge < successors[node].count {
                    work[work.count - 1].edge += 1
                    let successor = successors[node][frame.edge]
                    if let found = discovery[successor] {
                        if onStack[successor] {
                            lowLink[node] = min(lowLink[node], found)
                        }
                    } else {
                        visit(successor)
                        work.append((successor, 0))
                    }
                    continue
                }
                work.removeLast()
                if let parent = work.last?.node {
                    lowLink[parent] = min(lowLink[parent], lowLink[node])
                }
                guard lowLink[node] == discovery[node] else { continue }
                var component: [Int] = []
                while let top = stack.popLast() {
                    onStack[top] = false
                    component.append(top)
                    if top == node {
                        break
                    }
                }
                components.append(component.sorted())
            }
        }
        return components.sorted { $0[0] < $1[0] }
    }

    /// Kahn's algorithm over an acyclic graph, taking the ready node that `precedes` the others each step.
    static func topologicalOrder(successors: [[Int]], precedes: (Int, Int) -> Bool) -> [Int] {
        var indegree = [Int](repeating: 0, count: successors.count)
        for list in successors {
            for successor in list {
                indegree[successor] += 1
            }
        }
        var ready = successors.indices.filter { indegree[$0] == 0 }
        var order: [Int] = []
        while let best = ready.indices.min(by: { precedes(ready[$0], ready[$1]) }) {
            let node = ready.remove(at: best)
            order.append(node)
            for successor in successors[node] {
                indegree[successor] -= 1
                if indegree[successor] == 0 {
                    ready.append(successor)
                }
            }
        }
        return order
    }

    private static func reaches(from start: Int, to goal: Int, successors: [Set<Int>]) -> Bool {
        var seen = [Bool](repeating: false, count: successors.count)
        var pending = [start]
        seen[start] = true
        while let node = pending.popLast() {
            if node == goal {
                return true
            }
            for successor in successors[node] where !seen[successor] {
                seen[successor] = true
                pending.append(successor)
            }
        }
        return false
    }
}
