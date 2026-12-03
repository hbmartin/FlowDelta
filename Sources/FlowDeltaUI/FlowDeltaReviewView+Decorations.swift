import FlowDeltaCore

/// The one place the Delta presentation decides what each node shows. The delta state and pairing confidence come
/// first; each overlay then adds its part in a fixed order, so overlays never overwrite one another's work.
extension FlowDeltaReviewView {
    func decorations(for projection: FunctionDeltaProjection) -> [StableID: FlowNodeDecoration] {
        var decorations = projection.states.mapValues { FlowNodeDecoration(state: $0) }
        for (id, nodeDelta) in projection.nodeDeltas {
            decorations[id]?.confidence = nodeDelta.confidence
        }
        applyRegionSummaries(to: &decorations, projection: projection)
        applyCoverage(to: &decorations, projection: projection)
        return decorations
    }

    /// The projection the Delta presentation draws: the function's projection with unchanged regions collapsed
    /// when that overlay is on.
    func displayedProjection(for function: FunctionFlowDelta) -> FunctionDeltaProjection {
        collapsingRegions(in: FunctionDeltaProjection(function))
    }
}
