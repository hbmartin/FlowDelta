import FlowDeltaCore
import FlowDeltaParse

extension BindingWalker {
    struct RustPresence {
        let definite: Bool
        let possible: Bool
    }

    struct RustBindings: Equatable {
        var definite: Set<String>
        var possible: Set<String>

        mutating func join(_ other: Self) {
            possible.formUnion(definite)
            possible.formUnion(other.definite)
            possible.formUnion(other.possible)
            definite.formIntersection(other.definite)
            possible.subtract(definite)
        }

        mutating func restore(_ shadows: [String: RustPresence]) {
            for (name, presence) in shadows {
                if presence.definite {
                    definite.insert(name)
                } else {
                    definite.remove(name)
                }
                if presence.possible {
                    possible.insert(name)
                } else {
                    possible.remove(name)
                }
            }
        }
    }

    enum RustTargetKind { case loop, block, future, tryBlock }

    struct RustTarget {
        let id: StableID
        let label: String?
        let kind: RustTargetKind
        let depth: Int
    }

    enum RustTransfer: Hashable {
        case exit(StableID), next(StableID)
    }

    private var rustBindings: RustBindings {
        get { RustBindings(definite: definitions, possible: possibleDefinitions) }
        set {
            definitions = newValue.definite
            possibleDefinitions = newValue.possible
        }
    }

    mutating func walkRustControl(_ node: SyntaxNode) -> Bool {
        switch node.kind {
        case "return_expression", "break_expression", "continue_expression":
            walkRustTransfer(node)
        case "try_expression", "try_block":
            walkRustTry(node)
        case "let_declaration":
            guard let alternative = node.firstChild(fieldName: "alternative") else { return false }
            walkRustLetElse(node, alternative: alternative)
        case "await_expression":
            guard walkRustAwait(node) else { return false }
        case "if_expression":
            walkRustConditionalControl(node)
        case "match_expression":
            walkRustValueControl(node)
        case "loop_expression", "while_expression", "for_expression":
            walkRustLoop(node)
        case "let_chain", "binary_expression":
            guard isRustShortCircuit(node) else { return false }
            let branches = rustConditionBranches(node)
            mergeBranches([branches.bindings.removing(from: branches.success), branches.failure])
        default:
            return false
        }
        return true
    }

    private mutating func walkRustTransfer(_ node: SyntaxNode) {
        let label = node.children.first { $0.kind == "label" }
        walkChildren(of: node, skipping: label)
        guard continues else { return }
        continues = false

        let isReturn = node.kind == "return_expression"
        let isContinue = node.kind == "continue_expression"
        let target = rustTargets.last { target in
            if isReturn {
                return target.kind == .future
            }
            if let label {
                return target.label == label.text
            }
            return target.kind == .loop
        }
        guard let target, !isContinue || target.kind == .loop else { return }
        transferRustBindings(to: isContinue ? .next(target.id) : .exit(target.id), leaving: target)
    }

    /// A `?` may leave the innermost try block or awaited future, with the definitions that reached it.
    private mutating func walkRustTry(_ node: SyntaxNode) {
        if node.kind == "try_block" {
            pushRustTarget(node, kind: .tryBlock)
            walkChildren(of: node)
            finishRustTarget(node)
            return
        }
        walkChildren(of: node)
        guard continues, let target = rustTargets.last(where: { $0.kind == .tryBlock || $0.kind == .future })
        else { return }
        transferRustBindings(to: .exit(target.id), leaving: target)
    }

    /// A `let … else` binds its pattern where the pattern matches. Its `else` diverges, so only its uses and the
    /// transfers it makes, such as a `break` out of a labeled block, leave it, never its bindings.
    private mutating func walkRustLetElse(_ node: SyntaxNode, alternative: SyntaxNode) {
        let pattern = node.firstChild(fieldName: "pattern")
        walkHeader(of: node) { $0.id == pattern?.id || $0.id == alternative.id }
        guard continues else { return }
        var failure = self
        failure.walk(alternative)
        freeUses.formUnion(failure.freeUses)
        mergeRustTransfers(from: failure)
        if let pattern {
            bind(pattern, alsoUse: false, declaring: true, rustPattern: true)
        }
    }

    /// Joins the bindings, with the outer ones that the scopes being left shadow, into those of the transfer.
    private mutating func transferRustBindings(to transfer: RustTransfer, leaving target: RustTarget) {
        var bindings = rustBindings
        for shadows in rustShadows.dropFirst(target.depth).reversed() {
            bindings.restore(shadows)
        }
        rustTransfers[transfer, default: bindings].join(bindings)
    }

    private mutating func pushRustTarget(_ node: SyntaxNode, kind: RustTargetKind) {
        rustTargets.append(RustTarget(
            id: node.id, label: node.children.first { $0.kind == "label" }?.text, kind: kind, depth: rustShadows.count
        ))
    }

    private mutating func closeRustScope() {
        if let shadows = rustShadows.popLast() {
            rustBindings.restore(shadows)
        }
    }

    private mutating func finishRustTarget(_ node: SyntaxNode) {
        if let exit = rustTransfers.removeValue(forKey: .exit(node.id)) {
            if continues {
                rustBindings.join(exit)
            } else {
                rustBindings = exit
            }
            continues = true
        }
        rustTargets.removeLast()
    }

    mutating func walkRustBlock(_ node: SyntaxNode) {
        let labeled = node.children.contains { $0.kind == "label" }
        if labeled {
            pushRustTarget(node, kind: .block)
        }
        let enclosingDeclarations = declarations
        declarations = []
        rustShadows.append([:])
        walkChildren(of: node)
        closeRustScope()
        declarations = enclosingDeclarations
        if labeled {
            finishRustTarget(node)
        }
    }

    private mutating func walkRustAwait(_ node: SyntaxNode) -> Bool {
        guard var operand = node.children.first(where: { $0.isNamed && !$0.kind.hasSuffix("comment") })
        else { return false }
        while operand.kind == "parenthesized_expression",
              let inner = operand.children.first(where: { $0.isNamed && !$0.kind.hasSuffix("comment") })
        {
            operand = inner
        }
        guard operand.kind == "async_block", !operand.children.contains(where: { $0.kind == "move" }),
              let body = operand.children.first(where: { $0.kind == "block" })
        else { return false }
        let outerTargets = rustTargets
        rustTargets = []
        pushRustTarget(operand, kind: .future)
        walk(body)
        finishRustTarget(operand)
        rustTargets = outerTargets
        return true
    }

    /// Back edges bring writes to the next iteration. Only an exit from the loop reaches the statement after it.
    private mutating func walkRustLoop(_ node: SyntaxNode) {
        guard let body = node.firstChild(fieldName: "body") else { return }
        if let value = node.firstChild(fieldName: "value") {
            walk(value)
        }
        guard continues else { return }

        let entry = rustBindings
        let condition = node.firstChild(fieldName: "condition")
        let pattern = node.firstChild(fieldName: "pattern")
        var header = entry
        var exits: RustBindings?
        pushRustTarget(node, kind: .loop)
        while true {
            var iteration = self
            iteration.rustTransfers = [:]
            iteration.rustBindings = header
            iteration.rustShadows.append([:])
            var normalExit = iteration.enterRustIteration(condition: condition, pattern: pattern)
            iteration.walk(body)
            iteration.closeRustScope()
            if let value = iteration.rustTransfers.removeValue(forKey: .exit(node.id)) {
                normalExit = Self.joinedRustBindings(normalExit, value)
            }
            if let normalExit {
                exits = Self.joinedRustBindings(exits, normalExit)
            }
            var nextHeader = header
            if iteration.continues {
                nextHeader.join(iteration.rustBindings)
            }
            if let back = iteration.rustTransfers.removeValue(forKey: .next(node.id)) {
                nextHeader.join(back)
            }
            mergeRustTransfers(from: iteration)
            freeUses.formUnion(iteration.freeUses)
            guard header != nextHeader else { break }
            header = nextHeader
        }
        rustTargets.removeLast()
        continues = exits != nil
        if let exits {
            rustBindings = exits
        }
    }

    private mutating func enterRustIteration(condition: SyntaxNode?, pattern: SyntaxNode?) -> RustBindings? {
        if let condition {
            var branches = rustConditionBranches(condition)
            branches.failure.closeRustScope()
            self = branches.success
            mergeRustTransfers(from: branches.failure)
            freeUses.formUnion(branches.failure.freeUses)
            return branches.failure.continues ? branches.failure.rustBindings : nil
        }
        guard let pattern else { return nil }
        let exit = rustBindings
        bind(pattern, alsoUse: false, declaring: true, rustPattern: true)
        return exit
    }

    private static func joinedRustBindings(_ first: RustBindings?, _ second: RustBindings) -> RustBindings {
        var joined = first ?? second
        joined.join(second)
        return joined
    }

    private mutating func mergeRustTransfers(from branch: Self) {
        for (transfer, bindings) in branch.rustTransfers {
            rustTransfers[transfer, default: bindings].join(bindings)
        }
    }

    /// Branch facts include the incoming definitions. Only definitions shared by every path can kill an earlier one.
    private mutating func mergeBranches(_ branches: [Self]) {
        guard !branches.isEmpty else { return }
        for branch in branches {
            freeUses.formUnion(branch.freeUses)
            mergeRustTransfers(from: branch)
        }
        let continuing = branches.filter(\.continues)
        continues = !continuing.isEmpty
        guard let first = continuing.first else { return }
        definitions = continuing.dropFirst().reduce(first.definitions) { $0.intersection($1.definitions) }
        possibleDefinitions = continuing.reduce(into: []) { possible, branch in
            possible.formUnion(branch.possibleDefinitions.union(branch.definitions))
        }
        possibleDefinitions.subtract(definitions)
    }

    private func isRustShortCircuit(_ node: SyntaxNode) -> Bool {
        if node.kind == "let_chain" {
            return true
        }
        guard node.kind == "binary_expression", let op = node.firstChild(fieldName: "operator") else { return false }
        return op.text == "&&" || op.text == "||"
    }

    /// Reaching facts for the outer bindings a successful condition shadows, saved before each binding.
    private struct ConditionBindings {
        var names: Set<String> = []
        var definite: Set<String> = []
        var possible: Set<String> = []
        var declared: Set<String> = []

        mutating func append(_ later: Self) {
            let new = later.names.subtracting(names)
            names.formUnion(new)
            definite.formUnion(later.definite.intersection(new))
            possible.formUnion(later.possible.intersection(new))
            declared.formUnion(later.declared.intersection(new))
        }

        func removing(from branch: BindingWalker) -> BindingWalker {
            var outer = branch
            outer.definitions.subtract(names)
            outer.definitions.formUnion(definite)
            outer.possibleDefinitions.subtract(names)
            outer.possibleDefinitions.formUnion(possible)
            outer.declarations.subtract(names)
            outer.declarations.formUnion(declared)
            return outer
        }
    }

    private struct ConditionBranches {
        var success: BindingWalker
        var failure: BindingWalker
        var bindings = ConditionBindings()
    }

    /// Both paths include evaluation effects. Only success keeps condition bindings in scope.
    private func rustConditionBranches(_ node: SyntaxNode) -> ConditionBranches {
        if node.kind == "let_chain" {
            var success = self
            var bindings = ConditionBindings()
            var failures: [Self] = []
            for term in node.children where term.isNamed && term.kind != "comment" {
                let branch = success.rustConditionBranches(term)
                failures.append(bindings.removing(from: branch.failure))
                bindings.append(branch.bindings)
                success = branch.success
            }
            var failure = self
            failure.mergeBranches(failures)
            return ConditionBranches(success: success, failure: failure, bindings: bindings)
        }
        if isRustShortCircuit(node), let lhs = node.firstChild(fieldName: "left"),
           let rhs = node.firstChild(fieldName: "right")
        {
            let first = rustConditionBranches(lhs)
            if node.firstChild(fieldName: "operator")?.text == "&&" {
                var second = first.success.rustConditionBranches(rhs)
                var failure = first.failure
                failure.mergeBranches([first.failure, first.bindings.removing(from: second.failure)])
                second.failure = failure
                var bindings = first.bindings
                bindings.append(second.bindings)
                second.bindings = bindings
                return second
            }
            let second = first.failure.rustConditionBranches(rhs)
            var success = self
            success.mergeBranches([
                first.bindings.removing(from: first.success), second.bindings.removing(from: second.success)
            ])
            return ConditionBranches(success: success, failure: second.failure)
        }
        var evaluation = self
        guard node.kind == "let_condition", let pattern = node.firstChild(fieldName: "pattern") else {
            evaluation.walk(node)
            return ConditionBranches(success: evaluation, failure: evaluation)
        }
        evaluation.walkChildren(of: node, skipping: pattern)
        var success = evaluation
        success.declarations = []
        success.bind(pattern, alsoUse: false, declaring: true, rustPattern: true)
        let names = success.declarations
        success.declarations.formUnion(evaluation.declarations)
        // A failed pattern also evaluates pattern constants, but binds none of its names.
        evaluation.freeUses.formUnion(success.freeUses)
        return ConditionBranches(
            success: success,
            failure: evaluation,
            bindings: ConditionBindings(
                names: names,
                definite: evaluation.definitions.intersection(names),
                possible: evaluation.possibleDefinitions.intersection(names),
                declared: evaluation.declarations.intersection(names)
            )
        )
    }

    private mutating func walkRustConditionalControl(_ node: SyntaxNode) {
        guard let condition = node.firstChild(fieldName: "condition") else {
            walkChildren(of: node)
            return
        }
        var branches = rustConditionBranches(condition)
        if let body = node.firstChild(fieldName: "consequence") {
            branches.success.walk(body)
        }
        if let body = node.firstChild(fieldName: "alternative") {
            branches.failure.walk(body)
        }
        mergeBranches([branches.bindings.removing(from: branches.success), branches.failure])
    }

    /// A Rust match used as the value of a larger expression.
    private mutating func walkRustValueControl(_ node: SyntaxNode) {
        if let value = node.firstChild(fieldName: "value") {
            walk(value)
        }
        guard continues, let body = node.firstChild(fieldName: "body") else { return }
        let arms = body.children.filter { $0.kind == "match_arm" }
        guard !arms.isEmpty else {
            continues = false
            return
        }
        var next = self
        var completed: [Self] = []
        for arm in arms {
            guard next.continues else { break }
            let entry = next
            var branch = entry
            branch.declarations = []
            branch.rustShadows.append([:])
            var guardBindings = ConditionBindings()
            if let pattern = arm.firstChild(fieldName: "pattern") {
                let parts = pattern.children.filter { $0.fieldName != "condition" && $0.kind != "if"
                    && !$0.kind.hasSuffix("comment")
                }
                let mustMatch = parts.count == 1 && isIrrefutableRustPattern(parts[0])
                    && !arm.children.contains(where: RustModules.configurationGatesItem)
                for child in parts where child.isNamed {
                    branch.bind(child, alsoUse: false, declaring: true, rustPattern: true)
                }
                if let condition = pattern.firstChild(fieldName: "condition") {
                    let guarded = branch.rustConditionBranches(condition)
                    branch = guarded.success
                    guardBindings = guarded.bindings
                    var failure = guarded.failure
                    failure.closeRustScope()
                    failure.declarations = entry.declarations
                    if mustMatch {
                        next = failure
                    } else {
                        next.mergeBranches([entry, failure])
                    }
                } else if mustMatch {
                    next.continues = false
                }
            }
            if let value = arm.firstChild(fieldName: "value") {
                branch.walk(value)
            }
            branch = guardBindings.removing(from: branch)
            branch.closeRustScope()
            branch.declarations = entry.declarations
            completed.append(branch)
        }
        mergeBranches(completed)
    }

    /// A bare name may be a constant. An explicit binding or an entirely irrefutable tuple needs no type lookup.
    private func isIrrefutableRustPattern(_ pattern: SyntaxNode) -> Bool {
        if pattern.text == "_" || pattern.kind == "remaining_field_pattern" {
            return true
        }
        let parts = pattern.children.filter { ($0.isNamed || $0.text == "_")
            && !$0.kind.hasSuffix("comment") && $0.kind != "mutable_specifier"
        }
        switch pattern.kind {
        case "mut_pattern", "ref_pattern":
            return parts.count == 1 && (parts[0].kind == "identifier" || isIrrefutableRustPattern(parts[0]))
        case "tuple_pattern":
            return parts.allSatisfy(isIrrefutableRustPattern)
        default:
            return false
        }
    }
}
