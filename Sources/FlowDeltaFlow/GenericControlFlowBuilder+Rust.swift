import FlowDeltaCore
import FlowDeltaParse

/// Lowering for the expression-oriented statements of Rust: a construct wrapped in an `expression_statement`, a
/// diverging macro, a `let … else`, a labeled `break` or `continue`, and the `?` that returns an error.
extension GenericControlFlowBuilder {
    /// The control construct, transfer or block that a wrapper statement holds, such as `if c { … };` or `unsafe { …
    /// }`;
    /// nil for any other statement, which stays one node.
    func wrappedConstruct(of statement: SyntaxNode) -> SyntaxNode? {
        guard profile.wrapperStatementKinds.contains(statement.kind) else { return nil }
        let named = statement.children.filter { $0.isNamed && !isComment($0) }
        guard named.count == 1, let inner = named.first else { return nil }
        let constructs = profile.conditionKinds.union(profile.loopKinds).union(profile.switchKinds)
            .union(profile.returnKinds).union(profile.breakKinds).union(profile.continueKinds)
            .union(profile.statementContainers).union(profile.wrapperStatementKinds)
        return constructs.contains(inner.kind) || isDivergingMacro(inner) ? inner : nil
    }

    /// A statement that never returns, such as `panic!(…)`, which leaves through the error exit as a throw does, or a
    /// `let pattern = value else { … }`, which continues where the pattern matches and runs its `else` where it does
    /// not; nil for any other statement.
    mutating func lowerDivergingOrGuard(
        _ statement: SyntaxNode,
        incoming: [GenericPendingExit],
        context: inout GenericFlowContext
    ) throws -> [GenericPendingExit]? {
        if isDivergingMacro(statement) {
            return try lowerTransfer(
                statement, incoming: incoming, target: context.errorTarget, kind: .throwFlow, context: context
            )
        }
        guard profile.language == .rust, statement.kind == "let_declaration",
              let otherwise = statement.firstChild(fieldName: "alternative")
        else { return nil }
        let start = statement.range.start.utf16Offset
        let elseStart = statement.children.first { !$0.isNamed && $0.kind == "else" }?.range.start ?? otherwise.range
            .start
        let header = statement.text.utf16Substring(0 ..< elseStart.utf16Offset - start)
        let condition = try sourceNode(statement, kind: .condition, label: compact(header))
        try connect(incoming, to: condition.id)
        try appendEarlyExit(from: condition.id, in: statement.firstChild(fieldName: "value"), context: context)
        var elseContext = context
        let elseExits = try lowerBranch(
            otherwise,
            incoming: [GenericPendingExit(nodeID: condition.id, edgeKind: .conditionFalse, label: "false")],
            context: &elseContext
        )
        return [GenericPendingExit(nodeID: condition.id, edgeKind: .conditionTrue, label: "true")] + elseExits
    }

    /// The targets a labeled `break 'outer` or `continue 'outer` jumps to; nil without a label, or for a label
    /// that names no loop around the statement.
    func labeledTarget(
        of statement: SyntaxNode, in context: GenericFlowContext
    ) -> (breakTarget: GenericTransferTarget, continueTarget: GenericTransferTarget)? {
        guard profile.labeledLoops, let label = statement.children.first(where: { $0.kind == "label" }) else {
            return nil
        }
        return context.labeledLoops[label.text]
    }

    /// Adds the edge by which a `?` in `syntax` returns an error from the node, unless every `?` is inside a closure,
    /// an async block or a nested item, which return from themselves.
    mutating func appendEarlyExit(from node: StableID, in syntax: SyntaxNode?, context: GenericFlowContext) throws {
        guard !profile.earlyExitKinds.isEmpty, let syntax else { return }
        var pending = [syntax]
        while let current = pending.popLast() {
            if profile.earlyExitKinds.contains(current.kind) {
                try appendEdge(source: node, target: context.errorTarget.nodeID, kind: .throwFlow, label: "?")
                return
            }
            if current.id != syntax.id, Self.ownFlowKinds.contains(current.kind) || current.kind.hasSuffix("_item") {
                continue
            }
            pending.append(contentsOf: current.children)
        }
    }

    /// Whether a statement is a call of a macro that never returns, such as `panic!(…)` or `unreachable!()`.
    func isDivergingMacro(_ statement: SyntaxNode) -> Bool {
        let call = statement.kind == "expression_statement"
            ? statement.children.first { $0.isNamed && !isComment($0) } : statement
        guard let call, call.kind == "macro_invocation", let name = call.firstChild(fieldName: "macro") else {
            return false
        }
        return profile.divergingMacros.contains(name.text)
    }

    /// Whether a node is an attribute or an empty statement, such as Rust's `#[allow(unused)]` or a stray `;`,
    /// which runs nothing.
    func isAttribute(_ node: SyntaxNode) -> Bool {
        profile.language == .rust
            && (node.kind == "attribute_item" || node.kind == "inner_attribute_item" || node.kind == "empty_statement")
    }

    /// Expressions whose body returns to themselves rather than from the function around them.
    private static let ownFlowKinds: Set<String> = ["closure_expression", "async_block"]
}
