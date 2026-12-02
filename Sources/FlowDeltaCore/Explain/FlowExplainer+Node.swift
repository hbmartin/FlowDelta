extension FlowExplainContext {
    /// The explanation of the node delta `id`, which the function must hold.
    func nodeExplanation(_ id: StableID) -> FlowNodeExplanation {
        let reported = function.nodes.first { $0.id == id }
        let node = nodes[id] ?? reported
        let old = node?.old
        let new = node?.new
        let causes = FlowExplainCauseTree(context: self).causes(of: id)
        let state = node?.state ?? .retained
        return FlowNodeExplanation(
            id: id,
            kind: (new ?? old)?.kind ?? .basicBlock,
            label: node.map(Self.label) ?? "",
            oldLabel: new != nil && old?.label != new?.label ? old?.label : nil,
            oldNodeID: old?.id,
            newNodeID: new?.id,
            oldLine: Self.startLine(of: old),
            newLine: Self.startLine(of: new),
            state: state,
            reportedState: reported?.state ?? state,
            confidence: node?.confidence,
            noise: node?.noise,
            visibility: visibility(of: id),
            causes: causes.causes,
            causesTruncated: causes.truncated,
            affectedNodes: references(inReadingOrder(shown.function.nodes.filter { affected in
                affected.causality.contains { $0.triggerID == id }
            }.map(\.id))),
            forwardSlice: slice(shown.function.forwardSlice(from: id), of: id),
            backwardSlice: slice(shown.function.backwardSlice(from: id), of: id),
            coverage: reported.flatMap(coverage(of:)),
            paths: paths(through: id),
            steps: steps(involving: id)
        )
    }

    /// The node under each noise policy, in `FlowNoisePolicy.allCases` order.
    private func visibility(of id: StableID) -> [FlowExplainVisibility] {
        FlowNoisePolicy.allCases.map { policy in
            let view = policy == options.noise ? shown : FlowNoiseFilter.apply(policy, to: function)
            let state = view.function.nodes.first { $0.id == id }?.state ?? .retained
            return FlowExplainVisibility(policy: policy, state: state, hidden: view.hiddenNodeIDs.contains(id))
        }
    }

    private func slice(_ members: Set<StableID>, of id: StableID) -> FlowExplainSlice {
        let changed = members.filter { member in
            member != id && nodes[member].map { Self.isChange($0.state) } == true
        }
        return FlowExplainSlice(nodeCount: members.count, changedNodes: references(inReadingOrder(changed)))
    }

    /// References to the shown node deltas with `ids`, in the order given; IDs the function lacks are left out.
    private func references(_ ids: [StableID]) -> [FlowExplainNodeReference] {
        ids.compactMap { id in
            nodes[id].map { node in
                FlowExplainNodeReference(
                    id: id,
                    label: Self.label(of: node),
                    state: node.state,
                    newLine: Self.startLine(of: node.new),
                    oldLine: Self.startLine(of: node.old)
                )
            }
        }
    }

    /// The path changes of the function whose steps include `id`, or nil without a path report. A function the
    /// report does not list has no changed paths.
    private func paths(through id: StableID) -> FlowExplainPaths? {
        guard let report = options.paths else { return nil }
        let candidates = report.functions.filter { $0.id == function.id }
        let delta = candidates.first { $0.path == function.path && $0.displayName == function.displayName }
            ?? candidates.first
        guard let delta else { return FlowExplainPaths(changes: [], truncated: false) }
        let changes = delta.paths.compactMap { change in
            change.steps.first { $0.nodeID == id }.map {
                FlowExplainPathChange(id: change.id, kind: change.kind, presence: $0.presence)
            }
        }
        return FlowExplainPaths(changes: changes, truncated: delta.truncated)
    }

    /// The function's walkthrough steps under the noise policy that highlight `id` or change something affecting it.
    /// Steps are made with every function delta that shares this one's ID, so their IDs match the full walkthrough's.
    private func steps(involving id: StableID) -> [FlowExplainStep] {
        let namesakes = report.functionDeltas.filter { $0.id == function.id }
        let entityID = function.entityChange.entityID
        return FlowWalkthrough.steps(for: namesakes.isEmpty ? [function] : namesakes, policy: options.noise)
            .compactMap { step in
                guard step.functionID == function.id, step.entityID == entityID else { return nil }
                let role: FlowExplainStepRole? = if step.nodeIDs.contains(id) {
                    .highlighted
                } else if step.affectedNodeIDs.contains(id) {
                    .affected
                } else {
                    nil
                }
                return role.map { FlowExplainStep(id: step.id, narration: step.narration, role: $0) }
            }
    }
}
