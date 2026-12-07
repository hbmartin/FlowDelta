/// Replays callback effects from the values present when the invocation runs.
struct ScriptInvocationEffects {
    typealias Location = ScriptReceiverFlow.Location
    typealias Mutation = ScriptReceiverFlow.Mutation

    enum Mode: Hashable {
        case synchronousPrefix
        case completion
    }

    struct State {
        var values: [Location: ScriptCallbackValue]
        var initialized: Set<Location> = []
        var writes: Set<Mutation> = []
        var definite: Set<StableID> = []
        var uninterrupted = true
    }

    enum Exit: Hashable {
        case normal
        case returned
        case thrown
        case suspended
        case blocked
        case jump(StableID, breaking: Bool)
    }

    struct Path {
        let exit: Exit
        var state: State
    }

    private struct Key: Hashable {
        let callable: StableID
        let mode: Mode
        let active: Set<StableID>
        let values: [Location: ScriptCallbackValue]
        let initialized: Set<Location>
        let parameters: [Location: ScriptCallbackValue]
    }

    struct Context {
        let active: Set<StableID>
        let mode: Mode
        var resultCall: StableID?
        var hasFinalizer = false
    }

    struct Control {
        let id: StableID
        var isLoop = false
        var isSwitch = false
        var labels: Set<String> = []
    }

    let flow: ScriptReceiverFlow
    let offset: Int
    let captureOffset: Int
    private var visitsLeft: Int
    var exhausted = false
    private(set) var wideningInvocationInspections = 0
    private var transfers: [Key: [Path]] = [:]
    var stops: [Path] = []
    var controls: [Control] = []

    init(flow: ScriptReceiverFlow, node: SyntaxNode, visitLimit: Int = 50000) {
        self.flow = flow
        offset = node.range.start.utf16Offset
        captureOffset = node.range.end.utf16Offset
        visitsLeft = visitLimit
    }

    mutating func effects(
        of node: SyntaxNode,
        closures: [SyntaxNode],
        direct: ScriptCallbackValue,
        arguments: [ScriptCallbackValue]?,
        overriding: [Location: ScriptCallbackValue]
    ) -> (writes: [Mutation], definite: Set<StableID>) {
        let initial = State(values: overriding)
        var result = initial
        let awaited = flow.awaitedCalls.contains(node.id)
        let executor = flow.promiseExecutor(in: node, closures: closures)
        let continues = invoke(
            node,
            closures: closures,
            direct: direct,
            arguments: arguments,
            state: &result,
            context: Context(active: [], mode: awaited ? .completion : .synchronousPrefix)
        )
        if exhausted {
            result = initial
            if direct.targets.count == 1, direct.truth == .truthy,
               let closure = closures.first(where: { direct.targets.contains($0.id) }),
               let parameters = flow.callbackParameters(for: closure, arguments: arguments)
            {
                result.values.merge(parameters) { _, new in new }
            }
            widen(
                closures.filter { !$0.kind.contains("generator") }.compactMap { $0.firstChild(fieldName: "body") },
                state: &result
            )
        }
        let published = result.writes.filter { $0.location.scope.contains(offset) }
        return (Array(published), exhausted || !continues || (executor == nil && !awaited) ? [] : result.definite)
    }

    func capture(_ location: Location, in state: State) -> ScriptCallbackValue? {
        state.values[location] ?? flow.capturedCallback(at: location, from: offset, through: captureOffset)
    }

    private mutating func run(
        _ closure: SyntaxNode, parameters: [Location: ScriptCallbackValue], from state: State, context: Context
    ) -> [Path] {
        guard !exhausted, !closure.kind.contains("generator"),
              let body = closure.firstChild(fieldName: "body") else { return [Path(exit: .normal, state: state)] }
        let range = body.range.utf16Range
        let incoming = state.values.filter { !range.contains($0.key.scope.lowerBound) }
        let initialized = state.initialized.filter { !range.contains($0.scope.lowerBound) }
        let key = Key(
            callable: closure.id,
            mode: context.mode,
            active: context.active,
            values: incoming,
            initialized: initialized,
            parameters: parameters
        )
        if let cached = transfers[key] {
            return cached.map { Path(exit: $0.exit, state: applying($0.state, to: state)) }
        }

        var local = State(values: incoming.merging(parameters) { _, value in value }, initialized: initialized)
        var paths: [Path]
        if context.active.contains(closure.id) || context.active.count >= 16 {
            widen([body], state: &local)
            paths = [Path(exit: .normal, state: local)]
        } else {
            let callerControls = controls
            let callerStops = stops
            controls = []
            stops = []
            var nested = Context(active: context.active.union([closure.id]), mode: context.mode)
            if body.kind != "statement_block", context.mode == .completion {
                nested.resultCall = ScriptReceiverFlow.resultCall(in: body)?.id
            }
            let fallsThrough = visit(body, state: &local, context: nested)
            paths = stops
            if fallsThrough {
                paths.append(Path(exit: .normal, state: local))
            } else if paths.isEmpty {
                paths.append(Path(exit: .blocked, state: local))
            }
            // Keep effects from paths which merged inside a loop or branch, including non-continuing paths.
            for index in paths.indices {
                paths[index].state.writes.formUnion(local.writes)
            }
            stops = callerStops
            controls = callerControls
        }
        paths = merged(paths).map { path in
            var result = path.state
            result.values = result.values.filter { location, value in
                !range.contains(location.scope.lowerBound) && incoming[location] != value
            }
            result.initialized = result.initialized.filter { !range.contains($0.scope.lowerBound) }
            return Path(exit: path.exit, state: result)
        }
        if !exhausted {
            transfers[key] = paths
        }
        return paths.map { Path(exit: $0.exit, state: applying($0.state, to: state)) }
    }

    func merged(_ paths: [Path]) -> [Path] {
        var order: [Exit] = []
        var groups: [Exit: [State]] = [:]
        for path in paths {
            if groups[path.exit] == nil {
                order.append(path.exit)
            }
            groups[path.exit, default: []].append(path.state)
        }
        return order.map { Path(exit: $0, state: joined(groups[$0] ?? [])) }
    }

    mutating func takeStops(from start: Int, where matches: (Exit) -> Bool = { _ in true }) -> [Path] {
        let paths = Array(stops[start...])
        stops.removeLast(stops.count - start)
        stops.append(contentsOf: paths.filter { !matches($0.exit) })
        return paths.filter { matches($0.exit) }
    }

    private func applying(_ transfer: State, to initial: State) -> State {
        var result = initial
        result.values.merge(transfer.values, uniquingKeysWith: { _, new in new })
        result.initialized.formUnion(transfer.initialized)
        result.writes.formUnion(transfer.writes)
        if result.uninterrupted {
            result.definite.formUnion(transfer.definite)
        }
        result.uninterrupted = result.uninterrupted && transfer.uninterrupted
        return result
    }

    @discardableResult
    mutating func visit(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        guard visitsLeft > 0 else {
            exhausted = true
            return false
        }
        visitsLeft -= 1
        if ScriptReceiverFlow.callables.contains(node.kind) || node.kind.hasSuffix("comment") {
            return true
        }
        if ScriptReceiverFlow.logicalOperator(node) != nil, let left = node.firstChild(fieldName: "left"),
           let right = node.firstChild(fieldName: "right")
        {
            return visitLogicalAssignment(node, left: left, right: right, state: &state, context: context)
        }
        if ScriptLoopCallbacks.loops.contains(node.kind) {
            return visitLoop(node, state: &state, context: context)
        }
        switch node.kind {
        case "try_statement":
            return visitTry(node, state: &state, context: context)
        case "return_statement":
            var returning = context
            if context.mode == .completion, let value = node.children.first(where: Self.isOperand) {
                returning.resultCall = ScriptReceiverFlow.resultCall(in: value)?.id
            }
            return visitChildren(node, state: &state, context: returning)
        case "labeled_statement":
            return visitLabel(node, state: &state, context: context)
        case "break_statement", "continue_statement":
            return visitJump(node, state: state)
        default:
            break
        }
        let branches = ScriptReceiverFlow.branches(of: node)
        if !branches.isEmpty {
            return visitBranches(branches, of: node, state: &state, context: context)
        }
        if ScriptReceiverFlow.isInvocation(node) {
            return visitInvocation(node, state: &state, context: context)
        }
        return visitChildren(node, state: &state, context: context)
    }

    static func isOperand(_ node: SyntaxNode) -> Bool {
        node.isNamed && !node.kind.hasSuffix("comment")
    }

    private mutating func visitChildren(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        for child in node.children where Self.isOperand(child) {
            if !visit(child, state: &state, context: context) {
                return false
            }
        }
        record(node, into: &state)
        return finish(node, state: &state, mode: context.mode)
    }

    private mutating func finish(_ node: SyntaxNode, state: inout State, mode: Mode) -> Bool {
        switch node.kind {
        case "throw_statement":
            stops.append(Path(exit: .thrown, state: state))
            return false
        case "return_statement":
            stops.append(Path(exit: .returned, state: state))
            return false
        case "await_expression" where mode == .synchronousPrefix:
            stops.append(Path(exit: .suspended, state: state))
            return false
        case "member_expression", "subscript_expression":
            state.uninterrupted = false
        default:
            break
        }
        return true
    }

    private mutating func visitLogicalAssignment(
        _ node: SyntaxNode, left: SyntaxNode, right: SyntaxNode, state: inout State, context: Context
    ) -> Bool {
        guard visit(left, state: &state, context: context) else { return false }
        let taken = flow.logicalAssignmentTaken(node) { capture($0, in: state) }
        if taken == false {
            return true
        }
        if taken == true {
            guard visit(right, state: &state, context: context) else { return false }
            record(node, into: &state)
            return true
        }
        var assigned = state
        if visit(right, state: &assigned, context: context) {
            record(node, into: &assigned)
            state = joined([state, assigned])
        } else {
            state.uninterrupted = false
            state.writes.formUnion(assigned.writes)
        }
        return true
    }

    private mutating func visitInvocation(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        let callee = node.firstChild(fieldName: "function")?.id
        let arguments = ScriptReceiverFlow.invocationArguments(in: node)
        let argumentIDs = Set(arguments.map(\.id))
        var passed: [ScriptCallbackValue] = []
        var direct = ScriptCallbackValue()
        var targets: Set<StableID> = []
        for operand in ScriptReceiverFlow.invocationOperands(in: node) {
            guard visit(operand, state: &state, context: context) else { return false }
            let value = flow.callbackValue(of: operand) { capture($0, in: state) }
            if operand.id == callee {
                direct = value
            }
            if argumentIDs.contains(operand.id) {
                passed.append(value)
            }
            if operand.fieldName != "constructor" {
                targets.formUnion(value.targets)
            }
        }
        let closures = targets.sorted().compactMap { flow.callableNodes[$0] }
        return invoke(
            node,
            closures: closures,
            direct: direct,
            arguments: arguments.contains { $0.kind == "spread_element" } ? nil : passed,
            state: &state,
            context: context
        )
    }

    private mutating func invoke(
        _ node: SyntaxNode,
        closures: [SyntaxNode],
        direct: ScriptCallbackValue,
        arguments: [ScriptCallbackValue]?,
        state: inout State,
        context: Context
    ) -> Bool {
        let prefix = Context(active: context.active, mode: .synchronousPrefix)
        if let executor = flow.promiseExecutor(in: node, closures: closures) {
            let outcomes = run(executor, parameters: [:], from: state, context: prefix)
            return resume(outcomes.map { result($0, absorbsThrow: true) }, state: &state)
        }
        if flow.completesImmediately(node) {
            return true
        }
        let known = direct.targets.count == 1 && direct.truth == .truthy
            ? closures.first(where: { direct.targets.contains($0.id) }) : nil
        let awaitsDirectly = flow.awaitedCalls.contains(node.id)
        let followsResult = context.resultCall == node.id
        let awaited = context.mode == .completion && (awaitsDirectly || followsResult && !context.hasFinalizer)
        let beforeCall = state
        if let closure = known {
            let parameters = flow.callbackParameters(for: closure, arguments: arguments)
            let mode: Mode = awaited ? .completion : .synchronousPrefix
            let invocation = Context(active: context.active, mode: mode)
            var outcomes = run(closure, parameters: parameters ?? [:], from: state, context: invocation)
            if followsResult && context.hasFinalizer && !awaitsDirectly,
               let body = closure.firstChild(fieldName: "body")
            {
                // Deferred promise effects can occur after the wrapper's finalizer. Keep both orders possible.
                var deferred = beforeCall
                deferred.values.merge(parameters ?? [:]) { _, new in new }
                widen([body], state: &deferred)
                for index in outcomes.indices {
                    outcomes[index].state = joined([outcomes[index].state, deferred])
                }
            }
            let boundTargets = parameters == nil ? [] : Set((arguments ?? []).flatMap(\.targets))
            let remaining = closures.filter { $0.id != closure.id && !boundTargets.contains($0.id) }
            if !remaining.isEmpty {
                let possibilities = possibleStates(
                    for: remaining, direct: direct.targets, awaited: awaited, from: beforeCall, context: context
                )
                for index in outcomes.indices {
                    outcomes[index].state = joined([outcomes[index].state] + possibilities)
                }
            }
            return resume(outcomes.map { result($0, absorbsThrow: !awaited && Self.isAsync(closure)) }, state: &state)
                && !exhausted
        }

        state.uninterrupted = false
        if !closures.isEmpty {
            state = joined(possibleStates(
                for: closures, direct: direct.targets, awaited: awaited, from: beforeCall, context: context
            ))
        }
        return !exhausted
    }

    private mutating func possibleStates(
        for closures: [SyntaxNode], direct: Set<StableID>, awaited: Bool, from state: State, context: Context
    ) -> [State] {
        var possible = state
        possible.uninterrupted = false
        var paths = [possible]
        for closure in closures {
            let completes = awaited && direct.contains(closure.id)
            let replay = Context(active: context.active, mode: completes ? .completion : .synchronousPrefix)
            paths += run(closure, parameters: [:], from: possible, context: replay).map(\.state)
        }
        return paths
    }

    private func result(_ path: Path, absorbsThrow: Bool) -> Path {
        switch path.exit {
        case .returned, .suspended:
            Path(exit: .normal, state: path.state)
        case .thrown where absorbsThrow:
            Path(exit: .normal, state: path.state)
        default:
            path
        }
    }

    private static func isAsync(_ closure: SyntaxNode) -> Bool {
        closure.children.contains { $0.kind == "async" }
    }

    func record(_ node: SyntaxNode, into state: inout State) {
        if node.kind == "variable_declarator", let pattern = node.firstChild(fieldName: "name") {
            let position = pattern.range.start.utf16Offset
            for name in ScriptReceiverFlow.names(in: pattern) {
                if let scope = flow.binding(name, at: position)?.scriptScope {
                    let location = Location(name: name, scope: scope)
                    if flow.lexicalInitializations[location] == node.range.end.utf16Offset {
                        state.initialized.insert(location)
                    }
                }
            }
        }
        let mutations = flow.writes(at: node) { capture($0, in: state) }
        if mutations.isEmpty {
            return
        }
        let (target, _) = ScriptReceiverFlow.writtenValue(of: node)
        let writesAtomically = target?.kind == "identifier"
            && (node.kind == "variable_declarator"
                || target.map { flow.isImmediatelyWritable($0, from: offset, initialized: state.initialized) } == true)
        for write in mutations {
            state.writes.insert(write)
            state.values[write.location] = write.callback
            if state.uninterrupted, writesAtomically {
                state.definite.insert(write.site)
            }
        }
        state.uninterrupted = state.uninterrupted && writesAtomically
    }

    private mutating func widen(_ roots: [SyntaxNode], state: inout State) {
        var widening = ScriptInvocationWidening(
            flow: flow, offset: offset, captureOffset: captureOffset, values: state.values
        )
        widening.visit(roots)
        state.uninterrupted = false
        state.values = widening.values
        state.writes.formUnion(widening.writes)
        wideningInvocationInspections += widening.invocationInspections
    }

    func joined(_ paths: [State]) -> State {
        guard var result = paths.first else { return State(values: [:]) }
        for path in paths.dropFirst() {
            let locations = Set(result.values.keys).union(path.values.keys)
            var values: [Location: ScriptCallbackValue] = [:]
            for location in locations {
                let left = capture(location, in: result) ?? ScriptCallbackValue()
                let right = capture(location, in: path) ?? ScriptCallbackValue()
                values[location] = left.joined(with: right)
            }
            result.values = values
            result.initialized.formIntersection(path.initialized)
            result.writes.formUnion(path.writes)
            result.definite.formIntersection(path.definite)
            result.uninterrupted = result.uninterrupted && path.uninterrupted
        }
        return result
    }
}
