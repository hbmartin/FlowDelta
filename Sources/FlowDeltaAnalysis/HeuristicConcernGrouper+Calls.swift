import FlowDeltaCore

extension HeuristicConcernGrouper {
    /// The behavioral members that call edges join, as member indices in caller and then callee order, in the order
    /// of the report's edges.
    ///
    /// An edge whose callee was found through its receiver's type, as a direct call or in an index store, or by a
    /// builder that does not say (a report from before 0.4), joins in any state. An edge found only through a unique
    /// member name (`CallResolution.name`) is weaker evidence: it joins only when the callee is added or removed, so
    /// that the call is what makes the name new or gone.
    static func callLinks(
        in report: RevisionFlowDeltaReport,
        members: [Member],
        behavioral: [Int]
    ) -> [(caller: Int, callee: Int)] {
        let identities = CallNodeIdentity(report)
        let indexByCallNode = Dictionary(behavioral.compactMap { index -> (StableID, Int)? in
            guard let entity = members[index].change.entityID, let node = identities.nodeByEntity[entity] else {
                return nil
            }
            return (node, index)
        }, uniquingKeysWith: { first, _ in first })
        return (report.callGraph?.edges ?? []).compactMap { edge in
            guard let caller = indexByCallNode[edge.caller], let callee = indexByCallNode[edge.callee],
                  caller != callee, joins(edge, callee: members[callee].change)
            else { return nil }
            return (caller, callee)
        }
    }

    /// Whether an edge to a changed callee joins the caller's concern, by how the edge found the callee.
    private static func joins(_ edge: CallGraphEdge, callee: EntityChange) -> Bool {
        switch edge.resolution {
        case .name?:
            callee.kind == .added || callee.kind == .removed
        case .direct?, .receiver?, .index?, nil:
            true
        }
    }
}
