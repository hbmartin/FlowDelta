import FlowDeltaCore

/// Coverage overlay hooks. The coverage overlay fills these in.
extension FlowDeltaReviewView {
    /// Adds each node's coverage to its decoration while the coverage overlay is on.
    func applyCoverage(to _: inout [StableID: FlowNodeDecoration], projection _: FunctionDeltaProjection) {}
}
