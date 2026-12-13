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
        let roots = statement.children.filter { $0.range.start < elseStart && !isComment($0) }
        let label = compact(header)
        let condition = try headerNode(statement, kind: .condition, roots: roots) { _, _ in label }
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
    ) -> (breakTarget: GenericTransferTarget, continueTarget: GenericTransferTarget?)? {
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
            if Self.ownFlowKinds.contains(current.kind) || current.kind.hasSuffix("_item") {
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
        let path = RustModules.pathSegments(name.text)
        guard let spelling = path.last, profile.divergingMacros.contains(spelling) else { return false }
        if path.count > 1 {
            return path.count == 2 && (path[0] == "std" || path[0] == "core")
        }
        let position = name.range.start.utf16Offset
        let module = RustModules.inlineModules(of: entity)
        if let rustFacts {
            if rustFacts.macros.contains(where: {
                $0.name == spelling && module.starts(with: $0.module) && $0.visibleAfter <= position
                    && ($0.scope?.contains(position) ?? true)
            }) {
                return false
            }
            if let imported = rustFacts.imports.first(where: {
                $0.local == spelling && $0.module == module && ($0.scope?.contains(position) ?? true)
            }) {
                return imported.path.count == 2 && ["std", "core"].contains(imported.path[0])
                    && profile.divergingMacros.contains(imported.path[1])
            }
        } else if entity.body.descendants.contains(where: { macro in
            macro.kind == "macro_definition" && macro.range.end.utf16Offset <= position
                && macro.firstChild(fieldName: "name")?.text == spelling
        }) {
            return false
        }
        return true
    }

    /// Each operand of a Rust let-chain is evaluated only after the previous operand succeeds.
    mutating func lowerRustCondition(
        _ syntax: SyntaxNode, incoming: [GenericPendingExit], context: GenericFlowContext
    ) throws -> (first: StableID, success: GenericPendingExit, failures: [GenericPendingExit]) {
        let terms = syntax.kind == "let_chain" ? syntax.children.filter { $0.isNamed && !isComment($0) } : [syntax]
        var first: StableID?
        var pending = incoming
        var failures: [GenericPendingExit] = []
        for term in terms.isEmpty ? [syntax] : terms {
            let condition = try sourceNode(term, kind: .condition, label: compact(term.text))
            first = first ?? condition.id
            try connect(pending, to: condition.id)
            try appendEarlyExit(from: condition.id, in: term, context: context)
            pending = [GenericPendingExit(nodeID: condition.id, edgeKind: .conditionTrue, label: "true")]
            failures.append(GenericPendingExit(nodeID: condition.id, edgeKind: .conditionFalse, label: "false"))
        }
        return (first ?? entryID, pending[0], failures)
    }

    mutating func lowerRustWhileChain(
        _ statement: SyntaxNode, condition: SyntaxNode, incoming: [GenericPendingExit], context: GenericFlowContext
    ) throws -> [GenericPendingExit] {
        let chain = try lowerRustCondition(condition, incoming: incoming, context: context)
        let after = try syntheticNode(role: .loopExit, near: statement, label: "after loop", ranges: [statement.range])
        var body = context
        let breakTarget = GenericTransferTarget(nodeID: after.id, finalizerDepth: context.finalizers.count)
        let continueTarget = GenericTransferTarget(nodeID: chain.first, finalizerDepth: context.finalizers.count)
        body.breakTarget = breakTarget
        body.continueTarget = continueTarget
        if let label = statement.children.first(where: { $0.kind == "label" }) {
            body.labeledLoops[label.text] = (breakTarget, continueTarget)
        }
        let exits = try lowerBranch(statement.firstChild(fieldName: "body"), incoming: [chain.success], context: &body)
        for exit in exits {
            try appendEdge(source: exit.nodeID, target: chain.first, kind: .loopBack, label: "next")
        }
        try connect(chain.failures, to: after.id)
        return [.open(after.id)]
    }

    /// Lowers a match's arms in source order. The decision dispatches to each arm, as a switch does to its cases, so
    /// that reordered arms are seen; an arm whose pattern or guard fails falls to the next arm, which is the order
    /// in which Rust tries them, and only a successful match carries the arm's bindings into its value.
    mutating func lowerRustArms(
        _ arms: [SyntaxNode], from decision: FlowNode, to join: FlowNode, context: GenericFlowContext
    ) throws -> [GenericPendingExit] {
        var pending: [GenericPendingExit] = []
        for (index, arm) in arms.enumerated() {
            guard let pattern = arm.firstChild(fieldName: "pattern") else { continue }
            let roots = pattern.children.filter { $0.fieldName != "condition" && $0.kind != "if" && !isComment($0) }
            let label = compact(FlowHeaderSyntax.text(of: roots, in: pattern))
            let armNode = try headerNode(arm, kind: .switchCase, roots: roots) { _, _ in label }
            try appendEdge(source: decision.id, target: armNode.id, kind: .switchCase, label: label)
            try connect(pending, to: armNode.id)
            pending = []
            if index + 1 < arms.count, label != "_" {
                pending.append(GenericPendingExit(nodeID: armNode.id, edgeKind: .conditionFalse, label: "no match"))
            }
            var entering = [GenericPendingExit(nodeID: armNode.id, edgeKind: .conditionTrue, label: "matched")]
            if let guardCondition = pattern.firstChild(fieldName: "condition") {
                let lowered = try lowerRustCondition(guardCondition, incoming: entering, context: context)
                entering = [lowered.success]
                pending += lowered.failures
            }
            var armContext = context
            let exits = try lowerSequence(switchStatements(in: arm), incoming: entering, context: &armContext)
            try connect(exits, to: join.id)
        }
        try connect(pending, to: join.id)
        return [.open(join.id)]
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
