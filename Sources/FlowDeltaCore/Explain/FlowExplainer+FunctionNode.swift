public extension FlowExplainer {
    /// Explains one node of a function delta the caller already holds, such as the function a review shows, without
    /// searching the report for it. Added in 0.4.
    ///
    /// `nodeID` is the node delta's ID, or failing that the ID of its node in the old or new graph, as
    /// `FlowExplainQuery.node(id:)` takes it; the explanation records that query. Pass `function` and `file` as the
    /// report holds them, not filtered for noise. Unlike a query, a node ID that another function delta also has is
    /// not ambiguous. Throws `FlowExplainError.notFound` when `function` has no such node.
    func explain(node nodeID: StableID, in function: FunctionFlowDelta, of file: FileFlowDelta) throws
        -> FlowExplanation
    {
        let query = FlowExplainQuery.node(id: nodeID)
        let node = function.nodes.first { $0.id == nodeID }
            ?? function.nodes.first { $0.old?.id == nodeID || $0.new?.id == nodeID }
        guard let node else { throw FlowExplainError.notFound(query) }
        let context = FlowExplainContext(report: report, options: options, file: file, function: function)
        return FlowExplanation(
            base: report.base,
            target: report.target,
            query: query,
            noise: options.noise,
            function: context.functionExplanation(),
            node: context.nodeExplanation(node.id)
        )
    }
}
