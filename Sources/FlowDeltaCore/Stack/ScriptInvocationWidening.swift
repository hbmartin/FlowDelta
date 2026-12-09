/// Finds possible callback writes when precise replay cannot continue. Callback targets grow
/// monotonically, so each operation runs once initially and again only when an input changes.
struct ScriptInvocationWidening {
    typealias Location = ScriptReceiverFlow.Location
    typealias Mutation = ScriptReceiverFlow.Mutation

    let flow: ScriptReceiverFlow
    let offset: Int
    let captureOffset: Int
    var synchronousOnly = false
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
        Set(readers.keys)
    }

    private var followed: Set<StableID> = []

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
            if flow.hasAsyncIterators, let receiver = ScriptReceiverFlow.iteratorReceiver(in: node) {
                let iterator = flow.callbackValue(of: receiver) { location in
                    reads.insert(location)
                    return capture(location)
                }
                followIterators(iterator, reading: &reads)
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
            addOperations(ScriptIteratorPrefix(flow: flow, statements: roots[...]).immediate)
        } else {
            pending.append(contentsOf: roots)
        }
    }

    private mutating func followIterators(_ value: ScriptCallbackValue, reading reads: inout Set<Location>) {
        guard case let .references(iterators, _) = value.iterator else { return }
        for iterator in iterators.sorted(by: { ($0.callable, $0.creation) < ($1.callable, $1.creation) }) {
            let location = flow.iteratorLocation(iterator)
            reads.insert(location)
            let progress = capture(location)?.iterator
            guard progress != .progress(.complete),
                  let body = flow.callableNodes[iterator.callable]?.firstChild(fieldName: "body")
            else { continue }
            if case let .progress(position) = progress, let frame = position.frame {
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
            if followed.insert(body.id).inserted {
                if synchronousOnly {
                    let start: Int
                    if case let .progress(position) = progress {
                        if case .pending = position {
                            continue
                        }
                        start = position.frame?.statement ?? 0
                    } else {
                        start = 0
                    }
                    let statements = body.children.filter(ScriptInvocationEffects.isOperand).dropFirst(start)
                    addOperations(ScriptIteratorPrefix(flow: flow, statements: statements).immediate)
                } else {
                    pending.append(body)
                }
            }
        }
    }

    private func capture(_ location: Location) -> ScriptCallbackValue? {
        values[location] ?? flow.capturedCallback(at: location, from: offset, through: captureOffset)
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
        if value != old {
            values[location] = value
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
