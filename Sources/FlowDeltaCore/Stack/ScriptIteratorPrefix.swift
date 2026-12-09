/// Orders the operations a budget-exhausted advance may reach before and after suspension.
struct ScriptIteratorPrefix {
    private struct Phase: OptionSet, Hashable {
        let rawValue: Int
        static let immediate = Self(rawValue: 1)
        static let deferred = Self(rawValue: 2)
    }

    private struct Transfer {
        var next: Phase
        var throwsFrom: Phase = []
        var returnsFrom: Phase = []
        var jumpsFrom: Phase = []

        mutating func include(_ other: Self) {
            next.formUnion(other.next)
            throwsFrom.formUnion(other.throwsFrom)
            returnsFrom.formUnion(other.returnsFrom)
            jumpsFrom.formUnion(other.jumpsFrom)
        }
    }

    private struct Entry: Hashable {
        let node: StableID
        let phase: Phase
    }

    private let flow: ScriptReceiverFlow
    private var transfers: [Entry: Transfer] = [:]
    private var immediateSites: Set<StableID> = []
    private var deferredSites: Set<StableID> = []
    private(set) var immediate: [SyntaxNode] = []
    private(set) var deferred: [SyntaxNode] = []
    private(set) var suspends = false

    init(flow: ScriptReceiverFlow, statements: ArraySlice<SyntaxNode>) {
        self.flow = flow
        _ = visit(statements, from: .immediate)
    }

    private mutating func visit(_ children: some Sequence<SyntaxNode>, from phase: Phase) -> Transfer {
        var result = Transfer(next: phase)
        for child in children where !result.next.isEmpty {
            let childResult = visit(child, from: result.next)
            result.next = []
            result.include(childResult)
        }
        return result
    }

    private mutating func visit(_ node: SyntaxNode, from phase: Phase) -> Transfer {
        guard !phase.isEmpty, !ScriptReceiverFlow.callables.contains(node.kind) else { return Transfer(next: phase) }
        let key = Entry(node: node.id, phase: phase)
        if let existing = transfers[key] {
            return existing
        }
        let outcome = evaluate(node, from: phase)
        transfers[key] = outcome
        return outcome
    }

    private mutating func evaluate(_ node: SyntaxNode, from phase: Phase) -> Transfer {
        if ScriptLoopCallbacks.loops.contains(node.kind) {
            return loop(node, from: phase)
        }
        switch node.kind {
        case "if_statement", "ternary_expression":
            return conditional(node, from: phase)
        case "try_statement":
            return protected(node, from: phase)
        case "switch_statement":
            return switched(node, from: phase)
        case "binary_expression", "augmented_assignment_expression":
            if let left = node.firstChild(fieldName: "left"), let right = node.firstChild(fieldName: "right"),
               let operatorKind = node.firstChild(fieldName: "operator")?.kind,
               ["&&", "||", "??", "&&=", "||=", "??="].contains(operatorKind)
            {
                return logical(node, left: left, right: right, operatorKind: operatorKind, from: phase)
            }
        default:
            break
        }
        let children = node.children.filter(ScriptInvocationEffects.isOperand)
        var result = visit(ordered(children, of: node), from: phase)
        finish(node, result: &result)
        return result
    }

    private func ordered(_ children: [SyntaxNode], of node: SyntaxNode) -> [SyntaxNode] {
        let (target, value) = ScriptReceiverFlow.writtenValue(of: node)
        if let target, let value, ["array_pattern", "object_pattern"].contains(target.kind) {
            return [value, target]
        }
        return children
    }

    private mutating func finish(_ node: SyntaxNode, result: inout Transfer) {
        let executing = result.next
        guard !executing.isEmpty else { return }
        appendOperation(node, from: executing)
        switch node.kind {
        case "await_expression":
            suspends = true
            let operand = node.children.first(where: ScriptInvocationEffects.isOperand)
            if let operand, flow.isPermanentlyPending(operand) {
                result.next = []
            } else {
                recordAdoption(of: operand)
                result.next = .deferred
                result.throwsFrom.insert(.deferred)
            }
        case "yield_expression":
            suspends = true
            recordAdoption(of: node.children.first(where: ScriptInvocationEffects.isOperand))
            result.next = []
        case "return_statement":
            result.returnsFrom.formUnion(executing)
            result.next = []
        case "throw_statement":
            result.throwsFrom.formUnion(executing)
            result.next = []
        case "break_statement", "continue_statement":
            result.jumpsFrom.formUnion(executing)
            result.next = []
        case "member_expression", "subscript_expression":
            result.throwsFrom.formUnion(executing)
        default:
            if ScriptReceiverFlow.isInvocation(node), !flow.completesImmediately(node) {
                result.throwsFrom.formUnion(executing)
            }
        }
    }

    private mutating func recordAdoption(of operand: SyntaxNode?) {
        if let operand {
            for result in ScriptReceiverFlow.resultNodes(in: operand) where ScriptReceiverFlow.isInvocation(result) {
                appendOperation(result, from: .deferred)
            }
        }
    }

    private mutating func appendOperation(_ node: SyntaxNode, from phase: Phase) {
        guard ScriptReceiverFlow.isInvocation(node) || ScriptReceiverFlow.writtenValue(of: node).0 != nil
        else { return }
        if phase.contains(.immediate), immediateSites.insert(node.id).inserted {
            immediate.append(node)
        }
        if phase.contains(.deferred), deferredSites.insert(node.id).inserted {
            deferred.append(node)
        }
    }

    private mutating func conditional(_ node: SyntaxNode, from phase: Phase) -> Transfer {
        let condition = node.firstChild(fieldName: "condition")
        var result = condition.map { visit($0, from: phase) } ?? Transfer(next: phase)
        let ready = result.next
        result.next = []
        let truth = Self.literalTruth(condition)
        if truth != false {
            result.include(node.firstChild(fieldName: "consequence").map { visit($0, from: ready) }
                ?? Transfer(next: ready))
        }
        if truth != true {
            result.include(node.firstChild(fieldName: "alternative").map { visit($0, from: ready) }
                ?? Transfer(next: ready))
        }
        return result
    }

    private mutating func logical(
        _ node: SyntaxNode, left: SyntaxNode, right: SyntaxNode, operatorKind: String, from phase: Phase
    ) -> Transfer {
        var result = visit(left, from: phase)
        let take = if operatorKind.hasPrefix("??") {
            Self.literalNullish(left)
        } else {
            Self.literalTruth(left).map { $0 == operatorKind.hasPrefix("&&") }
        }
        let ready = result.next
        if take == true {
            result.next = []
        }
        if take != false {
            let evaluated = visit(right, from: ready)
            appendOperation(node, from: evaluated.next)
            result.include(evaluated)
        }
        return result
    }

    private mutating func protected(_ node: SyntaxNode, from phase: Phase) -> Transfer {
        var result = node.firstChild(fieldName: "body").map { visit($0, from: phase) } ?? Transfer(next: phase)
        if let handler = node.firstChild(fieldName: "handler") {
            let caught = visit(handler, from: result.throwsFrom)
            result.throwsFrom = []
            result.include(caught)
        }
        guard let finalizer = node.firstChild(fieldName: "finalizer") else { return result }
        var output = visit(finalizer, from: result.next)
        let throwing = visit(finalizer, from: result.throwsFrom)
        let returning = visit(finalizer, from: result.returnsFrom)
        let jumping = visit(finalizer, from: result.jumpsFrom)
        let continues = output.next
        for transfer in [throwing, returning, jumping] {
            output.include(transfer)
        }
        output.next = continues
        output.throwsFrom.formUnion(throwing.next)
        output.returnsFrom.formUnion(returning.next)
        output.jumpsFrom.formUnion(jumping.next)
        return output
    }

    private mutating func switched(_ node: SyntaxNode, from phase: Phase) -> Transfer {
        let selector = node.firstChild(fieldName: "value")
        var result = selector.map { visit($0, from: phase) } ?? Transfer(next: phase)
        guard let body = node.firstChild(fieldName: "body") else { return result }
        var unmatched = result.next
        var fallthroughPhase: Phase = []
        var hasDefault = false
        result.next = []
        for arm in body.children where arm.kind == "switch_case" || arm.kind == "switch_default" {
            let value = arm.firstChild(fieldName: "value")
            if let value {
                let tested = visit(value, from: unmatched)
                unmatched = tested.next
                result.throwsFrom.formUnion(tested.throwsFrom)
            } else {
                hasDefault = true
            }
            let statements = arm.children.filter { ScriptInvocationEffects.isOperand($0) && $0.id != value?.id }
            let selected = visit(statements, from: unmatched.union(fallthroughPhase))
            fallthroughPhase = selected.next
            result.next.formUnion(selected.jumpsFrom)
            result.throwsFrom.formUnion(selected.throwsFrom)
            result.returnsFrom.formUnion(selected.returnsFrom)
        }
        result.next.formUnion(fallthroughPhase)
        if !hasDefault {
            result.next.formUnion(unmatched)
        }
        return result
    }

    private mutating func loop(_ node: SyntaxNode, from phase: Phase) -> Transfer {
        guard let body = node.firstChild(fieldName: "body") else { return Transfer(next: phase) }
        let parts = node.children.filter(ScriptInvocationEffects.isOperand)
        if node.kind == "do_statement" {
            let first = visit(parts, from: phase)
            var result = first
            result.include(visit(parts, from: first.next))
            result.next.formUnion(result.jumpsFrom)
            return result
        }
        let increment = node.firstChild(fieldName: "increment")
        let entry = parts.filter { $0.id != body.id && $0.id != increment?.id }
        let prefix = visit(entry, from: phase)
        if Self.literalTruth(node.firstChild(fieldName: "condition")) == false {
            return prefix
        }
        let iteration = [body] + (increment.map { [$0] } ?? [])
        let first = visit(iteration, from: prefix.next)
        var result = prefix
        result.include(first)
        result.include(visit(entry + iteration, from: first.next.union(first.jumpsFrom)))
        result.next.formUnion(result.jumpsFrom)
        return result
    }

    private static func literalTruth(_ node: SyntaxNode?) -> Bool? {
        switch ScriptReceiverFlow.callbackOperand(node)?.kind {
        case "true": true
        case "false", "null": false
        default: nil
        }
    }

    private static func literalNullish(_ node: SyntaxNode) -> Bool? {
        switch ScriptReceiverFlow.callbackOperand(node)?.kind {
        case "null": true
        case "true", "false", "number", "string": false
        default: nil
        }
    }
}
