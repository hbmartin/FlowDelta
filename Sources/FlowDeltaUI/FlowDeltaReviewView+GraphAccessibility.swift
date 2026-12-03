import AppKit
import FlowDeltaCore

/// How assistive apps read the review's graphs: each maximal region the builders recorded that is drawn and not
/// collapsed is a group named by its construct and changes. A collapsed summary reads as one node inside the region
/// that holds it.
extension FlowDeltaReviewView {
    /// Groups the Delta graph's nodes by the displayed function's regions. Call it after the graph is displayed.
    func groupDeltaRegions(of function: FunctionFlowDelta, projection: FunctionDeltaProjection) {
        let states = Dictionary(function.nodes.map { ($0.id, $0.state) }, uniquingKeysWith: { first, _ in first })
        let labels = Dictionary(
            function.nodes.compactMap { node in (node.new ?? node.old).map { (node.id, $0.label) } },
            uniquingKeysWith: { first, _ in first }
        )
        graphView.setAccessibilityRegions(Self.accessibilityRegions(
            FlowGraphCollapse.regions(of: function),
            states: states,
            labels: labels,
            drawn: Set(projection.graph.nodes.map(\.id)),
            summaries: overlays.regionCollapse.summaries
        ))
    }

    /// Groups one side's graph of Before/After by that graph's regions. Call it after the graph is displayed.
    func groupRegions(of graph: ControlFlowGraph, in view: FlowGraphView, states: [StableID: DeltaState]) {
        view.setAccessibilityRegions(Self.accessibilityRegions(
            graph.regions ?? FlowGraphAnalysis(graph).regions,
            states: states,
            labels: Dictionary(graph.nodes.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first }),
            drawn: Set(graph.nodes.map(\.id)),
            summaries: [:]
        ))
    }

    /// The groups of a drawn graph: the largest regions first (ties by ID), skipping a region that overlaps one
    /// taken, a collapsed region and a region inside one. A group holds the region's drawn nodes, with a summary
    /// standing for a collapsed region inside it, and counts all of the region's nodes.
    static func accessibilityRegions(
        _ regions: [FlowRegion],
        states: [StableID: DeltaState],
        labels: [StableID: String],
        drawn: Set<StableID>,
        summaries: [StableID: FlowCollapsedRegion]
    ) -> [FlowGraphAccessibilityRegion] {
        let collapsed = Set(summaries.values.map(\.regionID))
        var summaryOf: [StableID: StableID] = [:]
        for summary in summaries.values {
            for id in summary.nodeIDs {
                summaryOf[id] = summary.id
            }
        }
        var taken = Set<StableID>()
        var groups: [FlowGraphAccessibilityRegion] = []
        let candidates = regions.filter { !collapsed.contains($0.id) }.sorted { lhs, rhs in
            lhs.nodeIDs.count == rhs.nodeIDs.count ? lhs.id < rhs.id : lhs.nodeIDs.count > rhs.nodeIDs.count
        }
        for region in candidates where region.nodeIDs.allSatisfy({ !taken.contains($0) }) {
            let members = Set(region.nodeIDs.map { summaryOf[$0] ?? $0 }).intersection(drawn)
            // A region folded into a summary draws only that summary.
            guard !members.isEmpty, members.count > 1 || summaries[members.first ?? region.entryID] == nil else {
                continue
            }
            taken.formUnion(region.nodeIDs)
            let regionStates = region.nodeIDs.compactMap { states[$0] }
            groups.append(FlowGraphAccessibilityRegion(
                id: region.id,
                label: FlowGraphRegionGroup.label(
                    construct: FlowGraphCollapse.construct(kind: region.kind, entryLabel: labels[region.entryID]),
                    nodeCount: region.nodeIDs.count,
                    changedCount: regionStates.count { $0 == .added || $0 == .removed || $0 == .modified },
                    affectedCount: regionStates.count { $0 == .affected }
                ),
                nodeIDs: members
            ))
        }
        return groups
    }
}
