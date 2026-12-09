/// Replays callback effects from the values present when the invocation runs.
struct ScriptInvocationEffects {
    typealias Location = ScriptReceiverFlow.Location
    typealias Mutation = ScriptReceiverFlow.Mutation

    enum Mode: Hashable {
        case synchronousPrefix
        case deferredPrefix
        case completion
    }

    enum Exit: Hashable, Sendable {
        case normal
        case returned(ScriptCallbackValue.Truth)
        case thrown
        case suspended(Suspension)
        case returnedPromise(Settlement)
        case blocked
        case jump(StableID, breaking: Bool)
    }

    struct Suspension: Hashable, Sendable {
        let offset: Int
        let mayReject: Bool
        var adoption: [Settlement]?
        var isYield = false
    }

    struct DeferredScope: Hashable, Sendable {
        let range: Range<Int>
        let values: [Location: ScriptCallbackValue]
        let initialized: Set<Location>
        let maybeInitialized: Set<Location>
    }

    indirect enum Settlement: Hashable, Sendable {
        case fulfilled
        case rejected
        case unknown
        case continuation(Suspension, callable: StableID, active: Set<StableID>)
        case iteratorRequest(IteratorRequest)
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
        let receiverHints: [Location: ReceiverTypeHint]
        let initialized: Set<Location>
        let maybeInitialized: Set<Location>
        let parameters: [Location: ScriptCallbackValue]
        let generatorArguments: [PatternValue]?
        let deferredScope: Range<Int>?
    }

    struct Context {
        let active: Set<StableID>
        var mode: Mode
        var returning: Set<StableID> = []
        var awaiting: Set<StableID> = []
        var capturing: Set<StableID> = []
        var deferredScope: Range<Int>?
        var resumingAt: Int?
        var hasFinalizer = false
        var isAsync = false
        var iteratorReplay = false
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
    private(set) var iteratorPreviewInspections = 0
    private var transfers: [Key: [Path]] = [:]
    private struct ThrowSummary {
        var state: State
        var changedValues: Set<Location> = []
        var changedHints: Set<Location> = []
        var newWrites: Set<Mutation> = []
        var newInitializations: Set<Location> = []
    }

    private var pendingThrows: ThrowSummary?
    private var stops: [Path] = []
    var controls: [Control] = []
    var observedTry: StableID?
    var tryHandlerEntry: State?
    var tryFinalizerEntry: State?

    init(flow: ScriptReceiverFlow, node: SyntaxNode, visitLimit: Int = 50000, atEntry: Bool = false) {
        self.flow = flow
        offset = node.range.start.utf16Offset
        captureOffset = atEntry ? offset : node.range.end.utf16Offset
        visitsLeft = visitLimit
    }

    mutating func effects(
        of node: SyntaxNode,
        closures: [SyntaxNode],
        direct: ScriptCallbackValue,
        arguments: [ScriptCallbackValue]?,
        generatorArguments snapshots: [PatternValue]? = nil,
        iterator: ScriptCallbackValue? = nil,
        overriding: [Location: ScriptCallbackValue]
    ) -> (writes: [Mutation], definite: Set<StableID>, detached: Set<Mutation>) {
        let initial = State(values: overriding)
        let checkpoint = stopCheckpoint()
        var result = initial
        let awaited = flow.awaitedCalls.contains(node.id)
        let executor = flow.promiseExecutor(in: node, closures: closures)
        let context = Context(active: [], mode: awaited ? .completion : .synchronousPrefix)
        let actuals = if arguments != nil, flow.isGeneratorTarget(direct) {
            snapshots ?? sourceArgumentSnapshots(for: node)
        } else {
            [PatternValue]?.none
        }
        let continues = advanceIterator(iterator, at: node, state: &result, context: context) ?? invoke(
            node,
            closures: closures,
            direct: direct,
            arguments: arguments,
            generatorArguments: actuals,
            state: &result,
            context: context
        )
        if exhausted {
            result = initial
            if direct.targets.count == 1, direct.truth == .truthy,
               let closure = closures.first(where: { direct.targets.contains($0.id) }),
               let parameters = flow.callbackParameters(for: closure, arguments: arguments)
            {
                result.values.merge(parameters) { _, new in new }
            }
            widen(closures.flatMap(flow.replayRoots), state: &result)
            widenIterators(iterator, at: node.id, awaited: awaited, state: &result)
        }
        var published = result.writes.filter {
            $0.location.scope.contains(offset) && !ScriptReceiverFlow.isIteratorLocation($0.location)
        }
        var definite = exhausted || !continues || (executor == nil && !awaited) ? [] : result.definite
        let exceptions = takeStops(from: checkpoint) { $0 == .thrown }
        if flow.hasAsyncIterators {
            let outcomes = exhausted ? [result] : (continues ? [result] : []) + exceptions.map(\.state)
            for (location, value) in iteratorUpdates(in: joined(outcomes)) {
                published.insert(Mutation(location: location, hint: .init(), callback: value, site: node.id))
                definite.insert(node.id)
            }
            if !exhausted, continues {
                let results = Set(result.writes.map(\.location).filter(ScriptReceiverFlow.isIteratorResult))
                for location in results {
                    if let value = result.values[location] {
                        published.insert(Mutation(location: location, hint: .init(), callback: value, site: node.id))
                        definite.insert(node.id)
                    }
                }
            }
        }
        return (Array(published), definite, result.detached.filter { $0.location.scope.contains(offset) })
    }

    func capture(_ location: Location, in state: State) -> ScriptCallbackValue? {
        state.values[location] ?? flow.capturedCallback(at: location, from: offset, through: captureOffset)
    }

    mutating func run(
        _ closure: SyntaxNode,
        parameters: [Location: ScriptCallbackValue],
        from state: State,
        context: Context,
        generatorArguments: [PatternValue]? = nil
    ) -> [Path] {
        guard !exhausted, let body = closure.firstChild(fieldName: "body") else {
            return [Path(exit: .normal, state: state)]
        }
        let generator = Self.isGenerator(closure)
        let range = body.range.utf16Range
        let incoming = state.values.filter { !range.contains($0.key.scope.lowerBound) }
        let receiverHints = state.receiverHints.filter { !range.contains($0.key.scope.lowerBound) }
        let initialized = state.initialized.filter { !range.contains($0.scope.lowerBound) }
        let maybeInitialized = state.maybeInitialized.filter { !range.contains($0.scope.lowerBound) }
        let key = Key(
            callable: closure.id,
            mode: context.mode,
            active: context.active,
            values: incoming,
            receiverHints: receiverHints,
            initialized: initialized,
            maybeInitialized: maybeInitialized,
            parameters: parameters,
            generatorArguments: generatorArguments,
            deferredScope: context.deferredScope
        )
        if let cached = transfers[key] {
            return cached.map { Path(exit: $0.exit, state: applying($0.state, to: state)) }
        }

        var local = State(
            values: incoming.merging(parameters) { _, value in value },
            receiverHints: receiverHints,
            initialized: initialized,
            maybeInitialized: maybeInitialized
        )
        var paths: [Path]
        if context.active.contains(closure.id) || context.active.count >= 16 {
            widen(flow.replayRoots(of: closure), state: &local)
            let success: Exit = generator ? .returned(.truthy) : .normal
            paths = [Path(exit: success, state: local), Path(exit: .thrown, state: local)]
        } else {
            flushThrows()
            let callerControls = controls
            let callerStops = stops
            controls = []
            stops = []
            var nested = Context(
                active: context.active.union([closure.id]),
                mode: context.mode,
                isAsync: !generator && Self.isAsync(closure)
            )
            nested.deferredScope = context.deferredScope
            let expressionBody = !generator && body.kind != "statement_block" && context.mode != .synchronousPrefix
            if expressionBody {
                nested.returning = Set(ScriptReceiverFlow.resultNodes(in: body).map(\.id))
            }
            let fallsThrough = generator
                ? initializeGeneratorParameters(
                    of: closure,
                    arguments: generatorArguments,
                    state: &local,
                    context: nested
                )
                : visit(body, state: &local, context: nested)
            flushThrows()
            paths = stops
            if fallsThrough {
                let exit: Exit = if generator {
                    .returned(.truthy)
                } else if body.kind == "statement_block" {
                    .normal
                } else {
                    returnExit(for: body, in: local, mode: context.mode)
                }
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
        paths = merged(paths).map {
            transfer(of: $0, scope: range, incoming: key, closure: closure, context: context)
        }
        if !exhausted {
            transfers[key] = paths
        }
        return paths.map { Path(exit: $0.exit, state: applying($0.state, to: state)) }
    }

    private func transfer(
        of path: Path,
        scope range: Range<Int>,
        incoming: Key,
        closure: SyntaxNode,
        context: Context
    ) -> Path {
        var result = path.state
        let exit = deferredExit(path.exit, state: result, range: range, closure: closure, context: context)
        if Self.isGenerator(closure), Self.isAsync(closure), case .returned = exit {
            result.iteratorFrame = ScriptIteratorFact.Frame(statement: 0, scope: range, state: result)
        }
        result.values = result.values.filter { location, value in
            !range.contains(location.scope.lowerBound) && incoming.values[location] != value
        }
        result.receiverHints = result.receiverHints.filter { location, hint in
            !range.contains(location.scope.lowerBound) && incoming.receiverHints[location] != hint
        }
        result.initialized = result.initialized.filter { !range.contains($0.scope.lowerBound) }
        result.maybeInitialized = result.maybeInitialized.filter { !range.contains($0.scope.lowerBound) }
        return Path(exit: exit, state: result)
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
        for location in pendingThrows?.changedHints ?? [] {
            let incoming = receiverHint(at: location, in: state)
            let previous = pendingThrows.map { receiverHint(at: location, in: $0.state) }
            pendingThrows?.state.receiverHints[location] = previous == incoming ? incoming : .init()
        }
        if let writes = pendingThrows?.newWrites {
            pendingThrows?.state.writes.formUnion(writes)
        }
        if let initializations = pendingThrows?.newInitializations {
            pendingThrows?.state.maybeInitialized.formUnion(initializations)
        }
        pendingThrows?.changedValues.removeAll(keepingCapacity: true)
        pendingThrows?.changedHints.removeAll(keepingCapacity: true)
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
        if flow.hasAsyncIterators {
            for (location, value) in transfer.values {
                updateCallback(value, at: location, in: &result)
            }
        } else {
            result.values.merge(transfer.values, uniquingKeysWith: { _, new in new })
        }
        result.receiverHints.merge(transfer.receiverHints, uniquingKeysWith: { _, new in new })
        result.initialized.formUnion(transfer.initialized)
        result.maybeInitialized.formUnion(transfer.maybeInitialized)
        result.writes.formUnion(transfer.writes)
        result.detached.formUnion(transfer.detached)
        if result.uninterrupted {
            result.definite.formUnion(transfer.definite)
        }
        result.uninterrupted = result.uninterrupted && transfer.uninterrupted
        result.iteratorFrame = transfer.iteratorFrame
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

    mutating func recordWideningInvocations(_ count: Int) {
        wideningInvocationInspections += count
    }

    mutating func recordIteratorPreview(inspected count: Int) {
        iteratorPreviewInspections += count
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
        case "yield_expression" where context.iteratorReplay:
            return visitIteratorYield(node, state: &state, context: context)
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

    static func isGenerator(_ closure: SyntaxNode) -> Bool {
        closure.kind.contains("generator")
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
        if updateCallback(write.callback, at: write.location, in: &state) {
            pendingThrows?.changedValues.insert(write.location)
        }
        if isNew {
            pendingThrows?.newWrites.insert(write)
        }
        if state.uninterrupted, definite {
            state.definite.insert(write.site)
        }
        if observedTry != nil, !ScriptReceiverFlow.isIteratorLocation(write.location) {
            let hint = receiverHint(at: write.location, in: state)
            let next = definite || hint == write.hint ? write.hint : ReceiverTypeHint()
            if state.receiverHints.updateValue(next, forKey: write.location) != next {
                pendingThrows?.changedHints.insert(write.location)
            }
        }
    }

    @discardableResult
    mutating func widen(
        _ roots: [SyntaxNode],
        state: inout State,
        operationsOnly: Bool = false,
        synchronousOnly: Bool = false,
        adopting: Set<StableID> = [],
        transformCapture: ((Location, ScriptCallbackValue?) -> ScriptCallbackValue?)? = nil
    ) -> (reads: Set<Location>, adopted: Set<Mutation>) {
        flushThrows()
        var widening = ScriptInvocationWidening(
            flow: flow, offset: offset, captureOffset: captureOffset, values: state.values
        )
        widening.synchronousOnly = synchronousOnly
        widening.transformCapture = transformCapture
        widening.adoptedSites = adopting
        widening.visit(roots, operationsOnly: operationsOnly)
        state.uninterrupted = false
        if widening.iteratorScopes.isEmpty {
            state.values = widening.values
            state.writes.formUnion(widening.writes)
        } else {
            let local = widening.iteratorScopes
            func visible(_ location: Location) -> Bool {
                !local.contains { $0.contains(location.scope.lowerBound) }
            }
            state.values.merge(widening.values.filter { visible($0.key) }) { _, value in value }
            state.writes.formUnion(widening.writes.filter { visible($0.location) })
        }
        if observedTry != nil {
            for write in widening.writes where !ScriptReceiverFlow.isIteratorLocation(write.location)
                && receiverHint(at: write.location, in: state) != write.hint
            {
                state.receiverHints[write.location] = ReceiverTypeHint()
            }
        }
        wideningInvocationInspections += widening.invocationInspections
        state.detached.formUnion(widenAsyncSuffixes(widening.detachedOperations, using: widening))
        return (widening.readLocations, widenAsyncSuffixes(widening.adoptedOperations, using: widening))
    }
}
