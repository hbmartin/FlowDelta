/// Finds possible callback writes when precise replay cannot continue. Callback targets grow
/// monotonically, so each operation runs once initially and again only when an input changes.
struct ScriptInvocationWidening {
    typealias Location = ScriptReceiverFlow.Location
    typealias Mutation = ScriptReceiverFlow.Mutation

    let flow: ScriptReceiverFlow
    let offset: Int
    let captureOffset: Int
    var synchronousOnly = false
    var transformCapture: ((Location, ScriptCallbackValue?) -> ScriptCallbackValue?)?
    private var grownLocations: Set<Location> = []
    private(set) var values: [Location: ScriptCallbackValue]
    private(set) var writes: Set<Mutation> = []
    private(set) var invocationInspections = 0
    private(set) var iteratorScopes: Set<Range<Int>> = []
    private var pending: [SyntaxNode] = []
    private var visited: Set<StableID> = []
    private var queue: [SyntaxNode] = []
    private var scheduled: Set<StableID> = []
    private var readers: [Location: [StableID: SyntaxNode]] = [:]
    var readLocations: Set<Location> {
        Set(readers.keys).union(grownLocations)
    }

    private struct IteratorStart: Hashable {
        let body: StableID
        let statement: Int
    }

    private var followed: Set<StableID> = []
    private var iteratorStarts: Set<IteratorStart> = []
    private var adoptedIteratorStarts: Set<IteratorStart> = []
    var adoptedSites: Set<StableID> = []
    /// Calls whose generators a `yield*` delegates to. Their bodies run as part of the delegating generator.
    var delegatedSites: Set<StableID> = []
    private var adoptedCallables: Set<StableID> = []
    private var asyncSuffixes: [StableID: [SyntaxNode]] = [:]
    private(set) var adoptedOperations: [SyntaxNode] = []
    private(set) var detachedOperations: [SyntaxNode] = []
    private(set) var detachedScopes: Set<Range<Int>> = []

    init(flow: ScriptReceiverFlow, offset: Int, captureOffset: Int, values: [Location: ScriptCallbackValue]) {
        self.flow = flow
        self.offset = offset
        self.captureOffset = captureOffset
        self.values = values
    }

    mutating func visit(_ roots: [SyntaxNode], operationsOnly: Bool = false) {
        if operationsOnly {
            addOperations(roots)
        } else {
            pending = roots
        }
        var next = 0
        while !pending.isEmpty || next < queue.count {
            discoverOperations()
            guard next < queue.count else { break }
            let operation = queue[next]
            next += 1
            scheduled.remove(operation.id)
            evaluate(operation)
            if next == queue.count {
                queue.removeAll(keepingCapacity: true)
                next = 0
            } else if next >= 1024, next >= queue.count / 2 {
                queue.removeFirst(next)
                next = 0
            }
        }
    }

    private mutating func addOperations(_ operations: [SyntaxNode]) {
        for operation in operations where visited.insert(operation.id).inserted {
            enqueue(operation)
        }
    }

    private mutating func discoverOperations() {
        while let node = pending.popLast() {
            guard !ScriptReceiverFlow.callables.contains(node.kind), visited.insert(node.id).inserted else {
                continue
            }
            pending.append(contentsOf: node.children.reversed().filter(\.isNamed))
            delegatedSites.formUnion(ScriptReceiverFlow.delegatedCalls(of: node).map(\.id))
            if ScriptReceiverFlow.writtenValue(of: node).0 != nil || ScriptReceiverFlow.isInvocation(node) {
                enqueue(node)
            }
        }
    }

    private mutating func enqueue(_ node: SyntaxNode) {
        if scheduled.insert(node.id).inserted {
            queue.append(node)
        }
    }

    private mutating func evaluate(_ node: SyntaxNode) {
        var reads: Set<Location> = []
        if ScriptReceiverFlow.isInvocation(node) {
            invocationInspections += 1
            let operands = ScriptReceiverFlow.invocationArguments(in: node)
            let arguments = ScriptReceiverFlow.leadingArguments(in: node) + operands.map { operand in
                flow.callbackValue(of: operand) { location in
                    reads.insert(location)
                    return capture(location)
                }
            }
            let direct = flow.callbackValue(of: node.firstChild(fieldName: "function")) { location in
                reads.insert(location)
                return capture(location)
            }
            if flow.hasAsyncIterators, ScriptReceiverFlow.iteratorMethod(in: node) == "next",
               let receiver = ScriptReceiverFlow.iteratorReceiver(in: node)
            {
                let iterator = flow.callbackValue(of: receiver) { location in
                    reads.insert(location)
                    return capture(location)
                }
                followIterators(iterator, adopted: adoptedSites.contains(node.id), reading: &reads)
            }
            register(node, reading: reads)
            let pass = operands.contains { $0.kind == "spread_element" } ? nil : arguments
            let targets = arguments.reduce(direct.targets) { $0.union($1.targets) }
            for id in targets.sorted() {
                guard let closure = flow.callableNodes[id] else { continue }
                if direct.targets.contains(id), let bound = flow.callbackParameters(for: closure, arguments: pass) {
                    for location in bound.keys.sorted(by: { $0.name < $1.name }) {
                        if let value = bound[location] {
                            grow(location, toInclude: value, initializesParameter: true)
                        }
                    }
                }
                if followed.insert(id).inserted {
                    follow(closure)
                }
                if delegatedSites.contains(node.id), direct.targets.contains(id),
                   ScriptInvocationEffects.isGenerator(closure), let body = closure.firstChild(fieldName: "body")
                {
                    followDelegate(
                        body, isAsync: ScriptInvocationEffects.isAsync(closure), adopted: adoptedSites.contains(node.id)
                    )
                }
                if adoptedSites.contains(node.id), direct.targets.contains(id), let suffix = asyncSuffixes[id],
                   adoptedCallables.insert(id).inserted
                {
                    adoptedOperations += suffix
                }
            }
        } else {
            let mutations = flow.writes(at: node) { location in
                reads.insert(location)
                return capture(location)
            }
            register(node, reading: reads)
            for write in mutations {
                writes.insert(write)
                grow(write.location, toInclude: write.callback)
            }
        }
    }

    private mutating func follow(_ closure: SyntaxNode) {
        let roots = flow.replayRoots(of: closure)
        if synchronousOnly, ScriptInvocationEffects.isAsync(closure), !ScriptInvocationEffects.isGenerator(closure) {
            let prefix = ScriptIteratorPrefix(flow: flow, statements: roots[...], isAsync: true)
            delegatedSites.formUnion(prefix.delegatedSites)
            addOperations(prefix.immediate)
            detachedOperations += prefix.deferred
            if !adoptedSites.isEmpty {
                asyncSuffixes[closure.id] = prefix.deferred
            }
            if let body = closure.firstChild(fieldName: "body") {
                detachedScopes.insert(body.range.utf16Range)
            }
        } else {
            pending.append(contentsOf: roots)
        }
    }

    private mutating func followIterators(
        _ value: ScriptCallbackValue, adopted: Bool, reading reads: inout Set<Location>
    ) {
        guard case let .references(iterators, _) = value.iterator else { return }
        for iterator in iterators.sorted(by: { $0.identity < $1.identity }) {
            let location = flow.iteratorLocation(iterator)
            reads.insert(location)
            let progress = capture(location)?.iterator
            guard let closure = flow.callableNodes[iterator.callable],
                  let body = closure.firstChild(fieldName: "body")
            else { continue }
            let position: ScriptIteratorFact.Progress? = if case let .progress(position) = progress {
                position
            } else {
                nil
            }
            if case .complete = position {
                continue
            }
            if synchronousOnly, case .pending = position {
                continue
            }
            if let frame = position?.frame {
                for location in frame.values.keys.sorted(by: {
                    ($0.scope.lowerBound, $0.scope.upperBound, $0.name)
                        < ($1.scope.lowerBound, $1.scope.upperBound, $1.name)
                }) {
                    if let value = frame.values[location] {
                        grow(location, toInclude: value, initializesParameter: true)
                    }
                }
            }
            iteratorScopes.insert(body.range.utf16Range)
            if synchronousOnly {
                followIteratorPrefix(
                    body,
                    at: position?.frame?.statement ?? 0,
                    isAsync: ScriptInvocationEffects.isAsync(closure),
                    adopted: adopted
                )
            } else if followed.insert(body.id).inserted {
                pending.append(body)
            }
        }
    }

    private mutating func followDelegate(_ body: SyntaxNode, isAsync: Bool, adopted: Bool) {
        iteratorScopes.insert(body.range.utf16Range)
        if synchronousOnly {
            followIteratorPrefix(body, at: 0, isAsync: isAsync, adopted: adopted)
        } else if followed.insert(body.id).inserted {
            pending.append(body)
        }
    }

    private mutating func followIteratorPrefix(_ body: SyntaxNode, at start: Int, isAsync: Bool, adopted: Bool) {
        let entry = IteratorStart(body: body.id, statement: start)
        let first = iteratorStarts.insert(entry).inserted
        let adoptedNow = isAsync && adopted && adoptedIteratorStarts.insert(entry).inserted
        guard first || adoptedNow else { return }
        let statements = body.children.filter(ScriptInvocationEffects.isOperand).dropFirst(start)
        let prefix = ScriptIteratorPrefix(flow: flow, statements: statements, isAsync: isAsync)
        delegatedSites.formUnion(prefix.delegatedSites)
        if first {
            addOperations(prefix.immediate)
        }
        if adoptedNow {
            adoptedOperations += prefix.deferred
        }
    }

    private func capture(_ location: Location) -> ScriptCallbackValue? {
        let base = values[location] ?? flow.capturedCallback(at: location, from: offset, through: captureOffset)
        return grownLocations.contains(location) ? base : transformCapture?(location, base) ?? base
    }

    private mutating func register(_ node: SyntaxNode, reading locations: Set<Location>) {
        for location in locations {
            readers[location, default: [:]][node.id] = node
        }
    }

    private mutating func grow(
        _ location: Location, toInclude incoming: ScriptCallbackValue, initializesParameter: Bool = false
    ) {
        let old = capture(location)
        // A possible write may leave the location untouched even when its prior value is unavailable.
        let value = old?.joined(with: incoming)
            ?? (initializesParameter ? incoming : ScriptCallbackValue().joined(with: incoming))
        if value != old || transformCapture != nil {
            values[location] = value
            if transformCapture != nil {
                grownLocations.insert(location)
            }
        }
        if value != old {
            enqueueReaders(of: location)
        }
    }

    private mutating func enqueueReaders(of location: Location) {
        for node in (readers[location] ?? [:]).values.sorted(by: { $0.id < $1.id }) {
            enqueue(node)
        }
    }
}

extension ScriptReceiverFlow {
    func replayRoots(of closure: SyntaxNode) -> [SyntaxNode] {
        ScriptInvocationEffects.isGenerator(closure) ? callbackFormals(in: closure)
            : closure.firstChild(fieldName: "body").map { [$0] } ?? []
    }
}

extension ScriptInvocationEffects {
    @discardableResult
    mutating func widen(
        _ roots: [SyntaxNode],
        state: inout State,
        operationsOnly: Bool = false,
        synchronousOnly: Bool = false,
        adopting: Set<StableID> = [],
        delegating: Set<StableID> = [],
        transformCapture: ((Location, ScriptCallbackValue?) -> ScriptCallbackValue?)? = nil
    ) -> (reads: Set<Location>, adopted: Set<Mutation>) {
        flushThrows()
        var widening = ScriptInvocationWidening(
            flow: flow, offset: offset, captureOffset: captureOffset, values: state.values
        )
        widening.synchronousOnly = synchronousOnly
        widening.transformCapture = transformCapture
        widening.adoptedSites = adopting
        widening.delegatedSites = delegating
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
        recordWideningInvocations(widening.invocationInspections)
        state.detached.formUnion(widenAsyncSuffixes(widening.detachedOperations, using: widening))
        return (widening.readLocations, widenAsyncSuffixes(widening.adoptedOperations, using: widening))
    }

    mutating func widenAsyncSuffixes(
        _ operations: [SyntaxNode], using prefix: ScriptInvocationWidening
    ) -> Set<Mutation> {
        guard !operations.isEmpty else { return [] }
        var continuation = ScriptInvocationWidening(
            flow: flow, offset: offset, captureOffset: captureOffset, values: prefix.values
        )
        continuation.delegatedSites = prefix.delegatedSites
        continuation.visit(operations, operationsOnly: true)
        recordWideningInvocations(continuation.invocationInspections)
        let scopes = prefix.detachedScopes.union(prefix.iteratorScopes).union(continuation.iteratorScopes)
        return continuation.writes.filter { write in
            !scopes.contains { $0.contains(write.location.scope.lowerBound) }
        }
    }
}
