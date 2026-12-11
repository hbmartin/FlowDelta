/// Orders the operations a budget-exhausted advance may reach before and after suspension.
struct ScriptIteratorPrefix {
    private struct Phase: OptionSet, Hashable {
        let rawValue: Int
        static let immediate = Self(rawValue: 1)
        static let deferred = Self(rawValue: 2)
    }

    private struct Jump: Hashable {
        let destination: StableID
        let breaking: Bool
    }

    private struct Transfer {
        var next: Phase
        var throwsFrom: Phase = []
        var returnsFrom: Phase = []
        var blocksFrom: Phase = []
        var jumps: [Jump: Phase] = [:]

        mutating func takeJump(to destination: StableID, breaking: Bool) -> Phase {
            jumps.removeValue(forKey: Jump(destination: destination, breaking: breaking)) ?? []
        }

        mutating func include(_ other: Self) {
            next.formUnion(other.next)
            includeAbrupt(other)
        }

        mutating func includeAbrupt(_ other: Self) {
            throwsFrom.formUnion(other.throwsFrom)
            returnsFrom.formUnion(other.returnsFrom)
            blocksFrom.formUnion(other.blocksFrom)
            jumps.merge(other.jumps) { $0.union($1) }
        }
    }

    private struct Entry: Hashable {
        let node: StableID
        let phase: Phase
    }

    private let flow: ScriptReceiverFlow
    private let resumeAfter: Int?
    private let isAsync: Bool
    private(set) var canThrowBeforeSuspending = false
    private(set) var mayThrow = false
    private(set) var mayReturn = false
    private(set) var mayYield = false
    private(set) var resumePoints: Set<StableID> = []
    private var controls: [ScriptInvocationEffects.Control] = []
    private var transfers: [Entry: Transfer] = [:]
    private var lexicalJumps: [StableID: Jump]?
    private var maximumTransfers: Int?
    private(set) var indexedNodes = 0
    var cleanupVisits: Int {
        indexedNodes + visitedTransfers
    }

    private(set) var exhausted = false
    private(set) var mayBlock = false
    private(set) var mayFallThrough = false
    private var immediateSites: Set<StableID> = []
    private var deferredSites: Set<StableID> = []
    var visitedTransfers: Int {
        transfers.count
    }

    private(set) var immediate: [SyntaxNode] = []
    private(set) var deferred: [SyntaxNode] = []
    private(set) var suspends = false
    private(set) var adoptedSites: Set<StableID> = []
    /// Calls whose generators a reachable `yield*` delegates to.
    private(set) var delegatedSites: Set<StableID> = []

    init(
        flow: ScriptReceiverFlow,
        statements: ArraySlice<SyntaxNode>,
        isAsync: Bool,
        resumeAfter: Int? = nil,
        includeInitialPrefix: Bool = true
    ) {
        self.flow = flow
        self.resumeAfter = resumeAfter
        self.isAsync = isAsync
        let outcome = visit(statements, from: includeInitialPrefix ? .immediate : .deferred)
        canThrowBeforeSuspending = outcome.throwsFrom.contains(.immediate)
        mayThrow = !outcome.throwsFrom.isEmpty
        mayReturn = !outcome.returnsFrom.isEmpty
        mayBlock = !outcome.blocksFrom.isEmpty
        mayFallThrough = !outcome.next.isEmpty
    }

    init(flow: ScriptReceiverFlow, body: SyntaxNode, cleanup: [SyntaxNode], isAsync: Bool, maximumTransfers: Int) {
        self.flow = flow
        self.isAsync = isAsync
        resumeAfter = nil
        let index = Self.cleanupJumpTargets(in: body, budget: maximumTransfers)
        indexedNodes = index.visits
        lexicalJumps = index.targets
        self.maximumTransfers = maximumTransfers - index.visits
        guard index.targets != nil else {
            exhausted = true
            return
        }
        // Each region is independently enterable. A shared cache covers regions also reached through an ancestor.
        var outcome = Transfer(next: [])
        for root in cleanup {
            outcome.include(visit(root, from: .immediate))
            if exhausted {
                break
            }
        }
        mayThrow = !outcome.throwsFrom.isEmpty
        mayReturn = !outcome.returnsFrom.isEmpty
        mayBlock = !outcome.blocksFrom.isEmpty
        mayFallThrough = !outcome.next.isEmpty
    }

    private mutating func visit(_ children: some Sequence<SyntaxNode>, from phase: Phase) -> Transfer {
        var result = Transfer(next: phase)
        for child in children {
            guard !result.next.isEmpty else { break }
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
        if let maximumTransfers {
            guard maximumTransfers > 0 else {
                exhausted = true
                return Transfer(next: phase)
            }
            self.maximumTransfers = maximumTransfers - 1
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
        case "labeled_statement":
            return labeled(node, from: phase)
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
                result.blocksFrom.formUnion(executing)
                result.next = []
            } else {
                recordAdoption(of: operand)
                result.next = .deferred
                result.throwsFrom.insert(.deferred)
            }
        case "yield_expression":
            finishYield(node, result: &result)
        case "return_statement":
            if isAsync {
                recordAdoption(of: node.children.first(where: ScriptInvocationEffects.isOperand))
            }
            result.returnsFrom.formUnion(executing)
            result.next = []
        case "throw_statement":
            result.throwsFrom.formUnion(executing)
            result.next = []
        case "break_statement", "continue_statement":
            if let jump = jump(at: node) {
                result.jumps[jump, default: []].formUnion(executing)
            }
            result.next = []
        case "member_expression", "subscript_expression":
            result.throwsFrom.formUnion(executing)
        default:
            if ScriptReceiverFlow.isInvocation(node), !flow.completesImmediately(node) {
                result.throwsFrom.formUnion(executing)
            }
        }
    }

    private mutating func finishYield(_ node: SyntaxNode, result: inout Transfer) {
        suspends = true
        mayYield = true
        let operand = node.children.first(where: ScriptInvocationEffects.isOperand)
        if node.children.contains(where: { $0.kind == "*" }) {
            // The delegate runs until its own first yield, which may come after it awaits or never.
            for call in ScriptReceiverFlow.delegatedCalls(of: node) {
                delegatedSites.insert(call.id)
                appendOperation(call, from: .deferred)
            }
            result.throwsFrom.formUnion(isAsync ? .deferred : result.next)
            result.next = .deferred
            return
        }
        if isAsync {
            recordAdoption(of: operand)
        }
        if let resumeAfter, node.range.start.utf16Offset >= resumeAfter {
            // Each reachable yield contributes an entry immediately after it. Union the phases
            // while walking the shared suffix once, including yields inside compound statements.
            resumePoints.insert(node.id)
            result.next = [.immediate, .deferred]
        } else {
            result.next = resumeAfter == nil ? [] : .deferred
        }
        // An async generator awaits the yielded value, so a rejected promise throws at the yield.
        if isAsync, !Self.neverThenable(operand) {
            result.throwsFrom.insert(.deferred)
        }
    }

    private mutating func recordAdoption(of operand: SyntaxNode?) {
        guard let operand, let result = ScriptReceiverFlow.resultOperand(in: operand) else { return }
        if ScriptReceiverFlow.isInvocation(result) {
            if immediateSites.contains(result.id) {
                adoptedSites.insert(result.id)
            }
            return
        }
        if result.kind == "ternary_expression" {
            let truth = Self.literalTruth(result.firstChild(fieldName: "condition"))
            if truth != false {
                recordAdoption(of: result.firstChild(fieldName: "consequence"))
            }
            if truth != true {
                recordAdoption(of: result.firstChild(fieldName: "alternative"))
            }
        } else if result.kind == "binary_expression",
                  let operation = result.firstChild(fieldName: "operator")?.kind,
                  ["&&", "||", "??"].contains(operation)
        {
            let left = result.firstChild(fieldName: "left")
            let take = Self.takesRight(of: operation, left: left)
            if take != true, operation != "&&" {
                recordAdoption(of: left)
            }
            if take != false {
                recordAdoption(of: result.firstChild(fieldName: "right"))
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
        let take = Self.takesRight(of: operatorKind, left: left)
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
        output.blocksFrom.formUnion(result.blocksFrom)
        let throwing = visit(finalizer, from: result.throwsFrom)
        let returning = visit(finalizer, from: result.returnsFrom)
        let continues = output.next
        output.include(throwing)
        output.include(returning)
        output.throwsFrom.formUnion(throwing.next)
        output.returnsFrom.formUnion(returning.next)
        for (jump, phase) in result.jumps.sorted(by: {
            ($0.key.destination, $0.key.breaking ? 0 : 1) < ($1.key.destination, $1.key.breaking ? 0 : 1)
        }) {
            let jumping = visit(finalizer, from: phase)
            output.include(jumping)
            output.jumps[jump, default: []].formUnion(jumping.next)
        }
        output.next = continues
        return output
    }

    private mutating func switched(_ node: SyntaxNode, from phase: Phase) -> Transfer {
        let selector = node.firstChild(fieldName: "value")
        var result = selector.map { visit($0, from: phase) } ?? Transfer(next: phase)
        guard let body = node.firstChild(fieldName: "body") else { return result }
        let arms = body.children.filter { $0.kind == "switch_case" || $0.kind == "switch_default" }
        var selected: [StableID: Phase] = [:]
        var unmatched = result.next
        result.next = []
        for arm in arms {
            guard let value = arm.firstChild(fieldName: "value") else { continue }
            let tested = visit(value, from: unmatched)
            let matches = Self.literalMatch(selector, value)
            if matches != false {
                selected[arm.id] = tested.next
            }
            unmatched = matches == true ? [] : tested.next
            result.includeAbrupt(tested)
        }
        if let fallback = arms.first(where: { $0.kind == "switch_default" }) {
            selected[fallback.id] = unmatched
        } else {
            result.next = unmatched
        }
        var fallingThrough: Phase = []
        controls.append(.init(id: node.id, isSwitch: true))
        for arm in arms {
            let value = arm.firstChild(fieldName: "value")
            let statements = arm.children.filter { ScriptInvocationEffects.isOperand($0) && $0.id != value?.id }
            var outcome = visit(statements, from: fallingThrough.union(selected[arm.id] ?? []))
            fallingThrough = outcome.next
            result.next.formUnion(outcome.takeJump(to: node.id, breaking: true))
            result.includeAbrupt(outcome)
        }
        controls.removeLast()
        result.next.formUnion(fallingThrough)
        return result
    }

    private mutating func labeled(_ node: SyntaxNode, from phase: Phase) -> Transfer {
        let (body, labels, _) = ScriptLoopCallbacks.labeledBody(of: node)
        guard body.id != node.id else { return Transfer(next: phase) }
        if ScriptLoopCallbacks.loops.contains(body.kind) {
            return loop(body, from: phase, labels: labels)
        }
        controls.append(.init(id: node.id, labels: labels))
        var result = visit(body, from: phase)
        controls.removeLast()
        let breaks = result.takeJump(to: node.id, breaking: true)
        result.next.formUnion(breaks)
        return result
    }

    private mutating func loop(_ node: SyntaxNode, from phase: Phase, labels: Set<String> = []) -> Transfer {
        guard let body = node.firstChild(fieldName: "body") else { return Transfer(next: phase) }
        let collection = node.kind == "for_in_statement" ? node.firstChild(fieldName: "right") : nil
        let setup = node.firstChild(fieldName: "initializer") ?? collection
        let condition = node.firstChild(fieldName: "condition").flatMap { $0.kind == "empty_statement" ? nil : $0 }
        let increment = node.firstChild(fieldName: "increment")
        let target = collection == nil ? nil : node.firstChild(fieldName: "left")
        let repeatFirst = node.kind == "do_statement"
        let truth = condition == nil && collection == nil ? true : Self.literalTruth(condition)
        var result = setup.map { visit($0, from: phase) } ?? Transfer(next: phase)
        var entry = result.next
        result.next = []
        if ScriptReceiverFlow.isForAwait(node), !entry.isEmpty {
            // Every step, including the one that finds the iterable empty, awaits the iterator.
            suspends = true
            if ScriptReceiverFlow.isEmptyForAwait(node) {
                result.next = .deferred
                return result
            }
            result.throwsFrom.insert(.deferred)
            entry = .deferred
        }
        var seen: Phase = []
        while !entry.subtracting(seen).isEmpty {
            let fresh = entry.subtracting(seen)
            seen.formUnion(fresh)
            let tested = repeatFirst ? Transfer(next: fresh) : test(condition, from: fresh)
            result.includeAbrupt(tested)
            if !repeatFirst {
                if truth != true {
                    result.next.formUnion(tested.next)
                }
                if truth == false {
                    break
                }
            }
            let bound = test(target, from: tested.next)
            if target != nil {
                appendOperation(node, from: bound.next)
            }
            controls.append(.init(id: node.id, isLoop: true, labels: labels))
            var outcome = visit(body, from: bound.next)
            controls.removeLast()
            outcome.includeAbrupt(bound)
            let back = outcome.takeJump(to: node.id, breaking: false)
            result.next.formUnion(outcome.takeJump(to: node.id, breaking: true))
            result.includeAbrupt(outcome)
            let checked = test(repeatFirst ? condition : increment, from: outcome.next.union(back))
            result.includeAbrupt(checked)
            if repeatFirst, truth != true {
                result.next.formUnion(checked.next)
            }
            entry = repeatFirst && truth == false ? [] : checked.next
        }
        return result
    }

    private mutating func test(_ node: SyntaxNode?, from phase: Phase) -> Transfer {
        node.map { visit($0, from: phase) } ?? Transfer(next: phase)
    }

    static func takesRight(of operation: String, left: SyntaxNode?) -> Bool? {
        if operation.hasPrefix("??") {
            return literalNullish(left)
        }
        return literalTruth(left).map { $0 == operation.hasPrefix("&&") }
    }

    private static func literalMatch(_ selector: SyntaxNode?, _ candidate: SyntaxNode) -> Bool? {
        guard let left = ScriptReceiverFlow.callbackOperand(selector),
              let right = ScriptReceiverFlow.callbackOperand(candidate)
        else { return nil }
        let literals = ["true", "false", "null", "number", "string"]
        guard literals.contains(left.kind), literals.contains(right.kind) else { return nil }
        if left.kind != right.kind {
            return false
        }
        if left.kind == "number" || left.kind == "string" {
            return left.text == right.text ? true : nil
        }
        return true
    }

    static func literalTruth(_ node: SyntaxNode?) -> Bool? {
        guard let value = ScriptReceiverFlow.callbackOperand(node) else { return nil }
        switch value.kind {
        case "true": return true
        case "false", "null": return false
        case "await_expression": return literalTruth(value.children.first(where: ScriptInvocationEffects.isOperand))
        default: return nil
        }
    }

    private static func neverThenable(_ operand: SyntaxNode?) -> Bool {
        guard let operand else { return true }
        return ["number", "string", "template_string", "true", "false", "null", "undefined"]
            .contains(ScriptReceiverFlow.callbackOperand(operand)?.kind ?? "")
    }

    private static func literalNullish(_ node: SyntaxNode?) -> Bool? {
        switch ScriptReceiverFlow.callbackOperand(node)?.kind {
        case "null": true
        case "true", "false", "number", "string": false
        default: nil
        }
    }
}

extension ScriptIteratorPrefix {
    private func jump(at node: SyntaxNode) -> Jump? {
        if let lexicalJumps {
            return lexicalJumps[node.id]
        }
        let breaking = node.kind == "break_statement"
        let label = node.firstChild(fieldName: "label")?.text
        return ScriptInvocationEffects.jumpDestination(in: controls, label: label, breaking: breaking)
            .map { Jump(destination: $0, breaking: breaking) }
    }

    private enum JumpIndexStep {
        case visit(SyntaxNode, labels: Set<String>)
        case children([SyntaxNode], Int)
        case leave
    }

    private static func cleanupJumpTargets(
        in body: SyntaxNode, budget: Int
    ) -> (targets: [StableID: Jump]?, visits: Int) {
        var pending = [JumpIndexStep.visit(body, labels: [])]
        var controls: [ScriptInvocationEffects.Control] = []
        var result: [StableID: Jump] = [:]
        var remaining = budget
        while let step = pending.popLast() {
            switch step {
            case .leave:
                controls.removeLast()
            case let .children(nodes, index):
                if nodes.indices.contains(index) {
                    pending += [.children(nodes, index + 1), .visit(nodes[index], labels: [])]
                }
            case let .visit(node, labels):
                guard remaining > 0 else { return (nil, budget) }
                remaining -= 1
                guard ScriptInvocationEffects.isOperand(node), !ScriptReceiverFlow.callables.contains(node.kind)
                else { continue }
                if node.kind == "break_statement" || node.kind == "continue_statement" {
                    let breaking = node.kind == "break_statement"
                    let label = node.firstChild(fieldName: "label")?.text
                    guard let destination = indexJump(
                        in: controls,
                        label: label,
                        breaking: breaking,
                        budget: &remaining
                    )
                    else {
                        if remaining == 0 {
                            return (nil, budget)
                        }
                        continue
                    }
                    result[node.id] = Jump(destination: destination, breaking: breaking)
                } else if !indexChildren(
                    node,
                    labels: labels,
                    controls: &controls,
                    pending: &pending,
                    budget: &remaining
                ) {
                    return (nil, budget)
                }
            }
        }
        return (result, budget - remaining)
    }

    private static func indexChildren(
        _ node: SyntaxNode,
        labels: Set<String>,
        controls: inout [ScriptInvocationEffects.Control],
        pending: inout [JumpIndexStep],
        budget: inout Int
    ) -> Bool {
        if node.kind == "labeled_statement" {
            guard let (target, names) = indexedLabels(of: node, budget: &budget) else { return false }
            if target.id == node.id {
                return true
            }
            if ScriptLoopCallbacks.loops.contains(target.kind) {
                pending.append(.visit(target, labels: names))
            } else {
                controls.append(.init(id: node.id, labels: names))
                pending += [.leave, .visit(target, labels: [])]
            }
        } else {
            let loop = ScriptLoopCallbacks.loops.contains(node.kind)
            if loop || node.kind == "switch_statement" {
                controls.append(.init(id: node.id, isLoop: loop, isSwitch: !loop, labels: labels))
                pending.append(.leave)
            }
            pending.append(.children(node.children, 0))
        }
        return true
    }

    private static func indexedLabels(of first: SyntaxNode, budget: inout Int) -> (SyntaxNode, Set<String>)? {
        var target = first
        var names: Set<String> = []
        while target.kind == "labeled_statement",
              let label = target.firstChild(fieldName: "label"), let child = target.firstChild(fieldName: "body")
        {
            if target.id != first.id {
                guard budget > 0 else { return nil }
                budget -= 1
            }
            names.insert(label.text)
            target = child
        }
        return (target, names)
    }

    private static func indexJump(
        in controls: [ScriptInvocationEffects.Control], label: String?, breaking: Bool, budget: inout Int
    ) -> StableID? {
        for control in controls.reversed() {
            guard budget > 0 else { return nil }
            budget -= 1
            if let label {
                if control.labels.contains(label), breaking || control.isLoop {
                    return control.id
                }
            } else if control.isLoop || breaking && control.isSwitch {
                return control.id
            }
        }
        return nil
    }
}
