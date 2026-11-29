import FlowDeltaCore

extension GenericControlFlowBuilder {
    mutating func lowerTry(
        _ statement: SyntaxNode,
        incoming: [GenericPendingExit],
        context: GenericFlowContext
    ) throws -> [GenericPendingExit] {
        let attempt = try syntheticNode(role: .tryEntry, near: statement, label: "try")
        try connect(incoming, to: attempt.id)
        let join = try syntheticNode(role: .tryExit, near: statement, label: "after try")
        let catches = statement.children.filter { profile.catchKinds.contains($0.kind) }
        let finalizer = statement.children.first { profile.finallyKinds.contains($0.kind) }
        let dispatch = catches.isEmpty
            ? nil
            : try syntheticNode(role: .catchDispatch, near: statement, label: "catch")
        var bodyContext = context
        if let finalizer {
            bodyContext.finalizers.append(finalizer)
        }
        if let dispatch {
            bodyContext.errorTarget = GenericTransferTarget(
                nodeID: dispatch.id,
                finalizerDepth: bodyContext.finalizers.count
            )
        }
        var bodyExits = try lowerBranch(
            statement.firstChild(fieldName: "body"),
            incoming: [.open(attempt.id)],
            context: &bodyContext
        )
        bodyExits = try lowerFinally(finalizer, incoming: bodyExits, context: context)
        try connect(bodyExits, to: join.id)

        if let dispatch {
            if catches.allSatisfy({ $0.kind == "except_group_clause" }) {
                try lowerExceptionGroups(
                    catches,
                    dispatch: dispatch.id,
                    join: join.id,
                    finalizer: finalizer,
                    context: context
                )
            } else {
                try lowerCatches(catches, dispatch: dispatch.id, join: join.id, finalizer: finalizer, context: context)
            }
        }
        return [.open(join.id)]
    }

    private mutating func lowerCatches(
        _ catches: [SyntaxNode],
        dispatch: StableID,
        join: StableID,
        finalizer: SyntaxNode?,
        context: GenericFlowContext
    ) throws {
        for clause in catches {
            let exits = try lowerHandler(clause, dispatch: dispatch, finalizer: finalizer, context: context)
            try connect(lowerFinally(finalizer, incoming: exits, context: context), to: join)
        }
    }

    private mutating func lowerExceptionGroups(
        _ catches: [SyntaxNode],
        dispatch: StableID,
        join: StableID,
        finalizer: SyntaxNode?,
        context: GenericFlowContext
    ) throws {
        var gate = dispatch
        for clause in catches {
            let next = try syntheticNode(role: .nextExceptionGroup, near: clause, label: "remaining exceptions")
            var catchContext = context
            catchContext.errorTarget = GenericTransferTarget(
                nodeID: next.id,
                finalizerDepth: context.finalizers.count + (finalizer == nil ? 0 : 1)
            )
            let exits = try lowerHandler(clause, dispatch: gate, finalizer: finalizer, context: catchContext)
            try connect([.open(gate)] + exits, to: next.id)
            gate = next.id
        }
        try connect(lowerFinally(finalizer, incoming: [.open(gate)], context: context), to: join)

        // Unmatched exceptions and exceptions raised by handlers can both continue outward.
        let outer = context.errorTarget
        let pendingFinalizers = Array(context.finalizers.dropFirst(outer.finalizerDepth)) + [finalizer]
            .compactMap(\.self)
        let unhandled = try appendFinalizerExecutions(
            to: [.open(gate)],
            finalizers: pendingFinalizers,
            reason: FlowEdgeKind.throwFlow.rawValue
        )
        for exit in unhandled {
            try appendEdge(source: exit.nodeID, target: outer.nodeID, kind: .throwFlow, label: nil)
        }
    }

    private mutating func lowerHandler(
        _ clause: SyntaxNode,
        dispatch: StableID,
        finalizer: SyntaxNode?,
        context: GenericFlowContext
    ) throws -> [GenericPendingExit] {
        let catchNode = try sourceNode(clause, kind: .catchBlock, label: compact(clause.text))
        try appendEdge(source: dispatch, target: catchNode.id, kind: .catchFlow, label: "error")
        var catchContext = context
        if let finalizer {
            catchContext.finalizers.append(finalizer)
        }
        return try lowerSequence(statements(in: clause), incoming: [.open(catchNode.id)], context: &catchContext)
    }
}
