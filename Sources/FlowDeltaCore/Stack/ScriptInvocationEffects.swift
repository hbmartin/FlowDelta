/// Replays callback effects from the values present when the invocation runs.
struct ScriptInvocationEffects {
    typealias Location = ScriptReceiverFlow.Location
    typealias Mutation = ScriptReceiverFlow.Mutation

    enum Mode: Hashable {
        case synchronousPrefix
        case deferredPrefix
        case completion
    }

    struct State {
        var values: [Location: ScriptCallbackValue]
        var initialized: Set<Location> = []
        var maybeInitialized: Set<Location> = []
        var writes: Set<Mutation> = []
        var definite: Set<StableID> = []
        var detached: Set<Mutation> = []
        var uninterrupted = true
    }

    enum Exit: Hashable {
        case normal
        case returned
        case thrown
        case suspended(Suspension)
        case returnedPromise(Settlement)
        case blocked
        case jump(StableID, breaking: Bool)
    }

    struct Suspension: Hashable {
        let offset: Int
        let mayReject: Bool
    }

    struct DeferredScope: Hashable {
        let range: Range<Int>
        let values: [Location: ScriptCallbackValue]
        let initialized: Set<Location>
        let maybeInitialized: Set<Location>
    }

    indirect enum Settlement: Hashable {
        case fulfilled
        case rejected
        case unknown
        case continuation(Suspension, callable: StableID, active: Set<StableID>)
        case scoped(DeferredScope, Settlement)
        case finalizing(Settlement, Finalizer)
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
        let maybeInitialized: Set<Location>
        let parameters: [Location: ScriptCallbackValue]
        let deferredScope: Range<Int>?
    }

    struct Context {
        let active: Set<StableID>
        var mode: Mode
        var resultCalls: Set<StableID> = []
        var deferredScope: Range<Int>?
        var resumingAt: Int?
        var hasFinalizer = false
        var isAsync = false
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
    private struct ThrowSummary {
        var state: State
        var changedValues: Set<Location> = []
        var newWrites: Set<Mutation> = []
        var newInitializations: Set<Location> = []
    }

    private var pendingThrows: ThrowSummary?
    private var stops: [Path] = []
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
    ) -> (writes: [Mutation], definite: Set<StableID>, detached: Set<Mutation>) {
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
        let definite = exhausted || !continues || (executor == nil && !awaited) ? [] : result.definite
        return (Array(published), definite, result.detached.filter { $0.location.scope.contains(offset) })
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
        let maybeInitialized = state.maybeInitialized.filter { !range.contains($0.scope.lowerBound) }
        let key = Key(
            callable: closure.id,
            mode: context.mode,
            active: context.active,
            values: incoming,
            initialized: initialized,
            maybeInitialized: maybeInitialized,
            parameters: parameters,
            deferredScope: context.deferredScope
        )
        if let cached = transfers[key] {
            return cached.map { Path(exit: $0.exit, state: applying($0.state, to: state)) }
        }

        var local = State(
            values: incoming.merging(parameters) { _, value in value },
            initialized: initialized,
            maybeInitialized: maybeInitialized
        )
        var paths: [Path]
        if context.active.contains(closure.id) || context.active.count >= 16 {
            widen([body], state: &local)
            paths = [Path(exit: .normal, state: local), Path(exit: .thrown, state: local)]
        } else {
            flushThrows()
            let callerControls = controls
            let callerStops = stops
            controls = []
            stops = []
            var nested = Context(
                active: context.active.union([closure.id]), mode: context.mode, isAsync: Self.isAsync(closure)
            )
            nested.deferredScope = context.deferredScope
            let expressionBody = body.kind != "statement_block" && context.mode != .synchronousPrefix
            if expressionBody {
                nested.resultCalls = Set(ScriptReceiverFlow.resultCalls(in: body).map(\.id))
            }
            let fallsThrough = visit(body, state: &local, context: nested)
            flushThrows()
            paths = stops
            if fallsThrough {
                let exit: Exit = expressionBody && mayBeThenable(body, in: local) ? .returnedPromise(.unknown) : .normal
                paths.append(Path(exit: exit, state: local))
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
            let exit = deferredExit(path.exit, state: result, range: range, closure: closure, context: context)
            result.values = result.values.filter { location, value in
                !range.contains(location.scope.lowerBound) && incoming[location] != value
            }
            result.initialized = result.initialized.filter { !range.contains($0.scope.lowerBound) }
            result.maybeInitialized = result.maybeInitialized.filter { !range.contains($0.scope.lowerBound) }
            return Path(exit: exit, state: result)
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

    mutating func flushThrows() {
        if let pendingThrows {
            stops.append(Path(exit: .thrown, state: pendingThrows.state))
            self.pendingThrows = nil
        }
    }

    mutating func stopCheckpoint() -> Int {
        flushThrows()
        return stops.count
    }

    mutating func stop(_ path: Path) {
        flushThrows()
        stops.append(path)
    }

    mutating func recordPossibleThrow(in state: inout State) {
        state.uninterrupted = false
        if pendingThrows == nil {
            pendingThrows = ThrowSummary(state: state)
            return
        }
        // A straight-line span only inserts writes and initializations. Its first throw supplies the
        // intersection of definite facts. Subsequent throws only need the values and writes since the last one.
        for location in pendingThrows?.changedValues ?? [] {
            let incoming = capture(location, in: state) ?? ScriptCallbackValue()
            let outgoing = pendingThrows.flatMap { capture(location, in: $0.state) }
            pendingThrows?.state.values[location] = (outgoing ?? ScriptCallbackValue()).joined(with: incoming)
        }
        if let writes = pendingThrows?.newWrites {
            pendingThrows?.state.writes.formUnion(writes)
        }
        if let initializations = pendingThrows?.newInitializations {
            pendingThrows?.state.maybeInitialized.formUnion(initializations)
        }
        pendingThrows?.changedValues.removeAll(keepingCapacity: true)
        pendingThrows?.newWrites.removeAll(keepingCapacity: true)
        pendingThrows?.newInitializations.removeAll(keepingCapacity: true)
    }

    mutating func takeStops(from start: Int, where matches: (Exit) -> Bool = { _ in true }) -> [Path] {
        flushThrows()
        let paths = Array(stops[start...])
        stops.removeLast(stops.count - start)
        stops.append(contentsOf: paths.filter { !matches($0.exit) })
        return paths.filter { matches($0.exit) }
    }

    func applying(_ transfer: State, to initial: State) -> State {
        var result = initial
        result.values.merge(transfer.values, uniquingKeysWith: { _, new in new })
        result.initialized.formUnion(transfer.initialized)
        result.maybeInitialized.formUnion(transfer.maybeInitialized)
        result.writes.formUnion(transfer.writes)
        result.detached.formUnion(transfer.detached)
        if result.uninterrupted {
            result.definite.formUnion(transfer.definite)
        }
        result.uninterrupted = result.uninterrupted && transfer.uninterrupted
        return result
    }
}

extension ScriptInvocationEffects {
    mutating func consumeVisit() -> Bool {
        guard visitsLeft > 0 else {
            exhausted = true
            return false
        }
        visitsLeft -= 1
        return true
    }

    @discardableResult
    mutating func visit(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        guard consumeVisit() else { return false }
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
            return visitReturn(node, state: &state, context: context)
        case "await_expression":
            return visitAwait(node, state: &state, context: context)
        case "labeled_statement":
            return visitLabel(node, state: &state, context: context)
        case "break_statement", "continue_statement":
            return visitJump(node, state: state)
        default:
            return visitExpression(node, state: &state, context: context)
        }
    }

    private mutating func visitExpression(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        switch node.kind {
        case "type_annotation", "type_query", "type_arguments", "type_parameters":
            return true
        case "identifier", "shorthand_property_identifier", "undefined":
            return visitRead(node, state: &state, context: context)
        case "assignment_expression", "variable_declarator":
            let (target, value) = ScriptReceiverFlow.writtenValue(of: node)
            if let target, let value, target.kind == "array_pattern" || target.kind == "object_pattern" {
                return visitDestructuring(
                    target: target,
                    value: value,
                    declaring: node.kind == "variable_declarator",
                    state: &state,
                    context: context
                )
            }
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
            if ["field_definition", "public_field_definition"].contains(node.kind),
               child.fieldName == "value", !node.children.contains(where: { $0.kind == "static" })
            {
                continue
            }
            if Self.isBindingTarget(child, of: node) {
                if !visitPatternExpressions(child, state: &state, context: context) {
                    return false
                }
            } else if !visit(child, state: &state, context: context) {
                return false
            }
        }
        return record(node, into: &state, context: context) && finish(node, state: &state)
    }

    private mutating func finish(_ node: SyntaxNode, state: inout State) -> Bool {
        switch node.kind {
        case "throw_statement":
            stop(Path(exit: .thrown, state: state))
            return false
        case "member_expression", "subscript_expression":
            if !Self.isPlainLiteralRead(node) {
                recordPossibleThrow(in: &state)
            }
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
            return record(node, into: &state, context: context)
        }
        flushThrows()
        var assigned = state
        if visit(right, state: &assigned, context: context), record(node, into: &assigned, context: context) {
            flushThrows()
            state = joined([state, assigned])
        } else {
            flushThrows()
            state.uninterrupted = false
            state.writes.formUnion(assigned.writes)
        }
        return true
    }

    private mutating func visitInvocation(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        let callee = node.firstChild(fieldName: "function")?.id
        let arguments = ScriptReceiverFlow.invocationArguments(in: node)
        let argumentIDs = Set(arguments.map(\.id))
        var passed = ScriptReceiverFlow.leadingArguments(in: node)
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
        if let executor = flow.promiseExecutor(in: node, closures: closures) {
            flushThrows()
            let prefix = Context(active: context.active, mode: .synchronousPrefix)
            let outcomes = run(executor, parameters: [:], from: state, context: prefix)
            return resume(outcomes.map(executorResult), state: &state)
        }
        if flow.completesImmediately(node) {
            return true
        }
        flushThrows()
        let known = direct.targets.count == 1 && direct.truth == .truthy
            ? closures.first(where: { direct.targets.contains($0.id) }) : nil
        let awaitsDirectly = flow.awaitedCalls.contains(node.id)
        let followsResult = context.resultCalls.contains(node.id)
        let awaited = context.mode == .completion && awaitsDirectly
        let beforeCall = state
        if let closure = known {
            let parameters = flow.callbackParameters(for: closure, arguments: arguments)
            let mode = invocationMode(context, awaits: awaited, returnsResult: followsResult)
            var invocation = Context(active: context.active, mode: mode)
            invocation.deferredScope = context.deferredScope
            var outcomes = run(closure, parameters: parameters ?? [:], from: state, context: invocation)
            let mayEscape = closures.count > 1 && flow.callbackParametersMayEscape(in: closure)
            let formalCount = flow.callbackFormals(in: closure).count
            let boundTargets = mayEscape || parameters == nil
                ? [] : Set((arguments ?? []).prefix(formalCount).flatMap(\.targets))
            let remaining = closures.filter { $0.id != closure.id && !boundTargets.contains($0.id) }
            if !remaining.isEmpty {
                let before = possibleStates(
                    for: remaining, direct: [], awaited: false, from: beforeCall, context: context
                )
                for index in outcomes.indices {
                    let outcome = outcomes[index].state
                    let after = possibleStates(
                        for: remaining, direct: [], awaited: false, from: outcome, context: context
                    )
                    outcomes[index].state = joined([outcome] + before + after)
                }
            }
            let paths = invocationPaths(
                outcomes, isAsync: Self.isAsync(closure), awaits: awaited, returnsResult: followsResult
            )
            return resume(paths, state: &state) && !exhausted
        }

        if !closures.isEmpty {
            let completeDirect = awaited || followsResult && context.mode == .completion && !context.hasFinalizer
            state = joined(possibleStates(
                for: closures, direct: direct.targets, awaited: completeDirect, from: beforeCall, context: context
            ))
            if followsResult, !completeDirect {
                let pending = closures.filter { direct.targets.contains($0.id) && Self.isAsync($0) }
                widen(pending.compactMap { $0.firstChild(fieldName: "body") }, state: &state)
            }
        }
        recordPossibleThrow(in: &state)
        if followsResult {
            stop(Path(exit: .returnedPromise(.unknown), state: state))
            return false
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
            var replay = Context(active: context.active, mode: completes ? .completion : .synchronousPrefix)
            replay.deferredScope = direct.contains(closure.id) ? context.deferredScope
                : closure.firstChild(fieldName: "body")?.range.utf16Range
            paths += run(closure, parameters: [:], from: possible, context: replay).map(\.state)
        }
        return paths
    }

    static func isAsync(_ closure: SyntaxNode) -> Bool {
        closure.children.contains { $0.kind == "async" }
    }

    @discardableResult
    mutating func record(_ node: SyntaxNode, into state: inout State, context: Context) -> Bool {
        let declares = node.kind == "variable_declarator"
        let (target, value) = ScriptReceiverFlow.writtenValue(of: node)
        if declares, value == nil, let pattern = node.firstChild(fieldName: "name") {
            let position = pattern.range.start.utf16Offset
            for name in ScriptReceiverFlow.names(in: pattern) {
                if let scope = flow.binding(name, at: position)?.scriptScope {
                    let location = Location(name: name, scope: scope)
                    if flow.lexicalInitializations[location] == node.range.end.utf16Offset {
                        initialize(location, in: &state)
                    }
                }
            }
        }
        let mutations = flow.writes(at: node) { capture($0, in: state) }
        if let target, ["member_expression", "subscript_expression"].contains(target.kind) {
            recordPossibleThrow(in: &state)
        }
        guard !mutations.isEmpty else { return true }
        if target?.kind == "identifier", let write = mutations.first {
            return writeBinding(write, declaring: declares, state: &state, context: context)
        }
        if !declares {
            recordPossibleThrow(in: &state)
        }
        for write in mutations {
            applyWrite(write, definite: declares, to: &state)
        }
        return true
    }

    mutating func initialize(_ location: Location, in state: inout State) {
        state.initialized.insert(location)
        if state.maybeInitialized.insert(location).inserted {
            pendingThrows?.newInitializations.insert(location)
        }
    }

    mutating func applyWrite(_ write: Mutation, definite: Bool, to state: inout State) {
        let isNew = state.writes.insert(write).inserted
        if state.values.updateValue(write.callback, forKey: write.location) != write.callback {
            pendingThrows?.changedValues.insert(write.location)
        }
        if isNew {
            pendingThrows?.newWrites.insert(write)
        }
        if state.uninterrupted, definite {
            state.definite.insert(write.site)
        }
    }

    mutating func widen(_ roots: [SyntaxNode], state: inout State) {
        flushThrows()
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
            result.maybeInitialized.formUnion(path.maybeInitialized)
            result.writes.formUnion(path.writes)
            result.detached.formUnion(path.detached)
            result.definite.formIntersection(path.definite)
            result.uninterrupted = result.uninterrupted && path.uninterrupted
        }
        return result
    }
}
