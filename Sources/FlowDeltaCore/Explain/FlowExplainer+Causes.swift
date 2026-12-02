/// Follows a node's causality links back to the changes that trigger them.
///
/// Each trigger is one cause carrying every link that names it, and causes are sorted by the trigger's reading
/// order, then ID. The walk is depth first, but a trigger's own causes are listed only at its first occurrence at its
/// shortest link distance from the node, so a chain is never cut short by an earlier, deeper occurrence; its other
/// occurrences end as `repeated`. A trigger already on the chain ends it as a `cycle`, and a trigger at
/// `maximumDepth` links that has causes of its own ends it at the `depthLimit`. Every trigger's causes are listed at
/// most once, so the tree grows with the function's causality links, not with the number of chains.
struct FlowExplainCauseTree {
    let context: FlowExplainContext

    /// The causes of the node delta `root`, and whether a chain reached the depth limit.
    func causes(of root: StableID) -> (causes: [FlowExplainCause], truncated: Bool) {
        var walk = Walk(context: context)
        let depth = min(max(0, context.options.maximumDepth), FlowExplainOptions.depthCeiling)
        guard depth > 0 else {
            return ([], !walk.groups(of: root).isEmpty)
        }
        walk.measureDistances(from: root, upTo: depth)
        var ancestors: Set<StableID> = [root]
        let causes = walk.causes(of: root, level: 0, maximumDepth: depth, ancestors: &ancestors)
        return (causes, walk.truncated)
    }

    /// The links of one trigger to the node that names it.
    struct Group {
        let trigger: StableID
        let links: [FlowExplainLink]
    }

    private struct Walk {
        let context: FlowExplainContext
        private var groupsByNode: [StableID: [Group]] = [:]
        private var distance: [StableID: Int] = [:]
        private var expanded: Set<StableID> = []
        private(set) var truncated = false

        init(context: FlowExplainContext) {
            self.context = context
        }

        /// The triggers `id` names in its shown causality, in reading order, each with its sorted, distinct links.
        mutating func groups(of id: StableID) -> [Group] {
            if let groups = groupsByNode[id] {
                return groups
            }
            let links = Dictionary(grouping: context.nodes[id]?.causality ?? [], by: \.triggerID)
            let groups = context.inReadingOrder(links.keys).map { trigger in
                Group(trigger: trigger, links: Set(links[trigger, default: []].map(FlowExplainLink.init)).sorted {
                    ($0.basis.rawValue, $0.mechanism?.rawValue ?? "", $0.symbol ?? "", $0.explanation)
                        < ($1.basis.rawValue, $1.mechanism?.rawValue ?? "", $1.symbol ?? "", $1.explanation)
                })
            }
            groupsByNode[id] = groups
            return groups
        }

        /// Each trigger's fewest links from `root`, breadth first, up to `limit` links.
        mutating func measureDistances(from root: StableID, upTo limit: Int) {
            distance = [root: 0]
            var frontier = [root]
            var level = 0
            while !frontier.isEmpty, level < limit {
                level += 1
                var next: [StableID] = []
                for id in frontier {
                    for group in groups(of: id) where distance[group.trigger] == nil {
                        distance[group.trigger] = level
                        next.append(group.trigger)
                    }
                }
                frontier = next
            }
        }

        /// The causes of `id`, which sits `level` links from the root; `ancestors` are the nodes on its chain.
        mutating func causes(
            of id: StableID,
            level: Int,
            maximumDepth: Int,
            ancestors: inout Set<StableID>
        ) -> [FlowExplainCause] {
            var result: [FlowExplainCause] = []
            for group in groups(of: id) {
                let trigger = group.trigger
                let depth = level + 1
                guard let node = context.nodes[trigger] else {
                    result.append(FlowExplainCause(nodeID: trigger, links: group.links, end: .missing))
                    continue
                }
                let end: FlowExplainChainEnd?
                var causes: [FlowExplainCause] = []
                if ancestors.contains(trigger) {
                    end = .cycle
                } else if groups(of: trigger).isEmpty {
                    end = FlowExplainContext.isChange(node.state) ? .changed : .unchanged
                } else if distance[trigger] != depth || expanded.contains(trigger) {
                    end = .repeated
                } else if depth >= maximumDepth {
                    end = .depthLimit
                    truncated = true
                } else {
                    end = nil
                    expanded.insert(trigger)
                    ancestors.insert(trigger)
                    causes = self.causes(of: trigger, level: depth, maximumDepth: maximumDepth, ancestors: &ancestors)
                    ancestors.remove(trigger)
                }
                result.append(FlowExplainCause(
                    nodeID: trigger,
                    label: FlowExplainContext.label(of: node),
                    state: node.state,
                    newLine: FlowExplainContext.startLine(of: node.new),
                    oldLine: FlowExplainContext.startLine(of: node.old),
                    links: group.links,
                    end: end,
                    causes: causes
                ))
            }
            return result
        }
    }
}
