/// Iterator references travel with values. Progress belongs to the creation site so aliases share it.
enum ScriptIteratorFact: Hashable, Sendable {
    struct Reference: Hashable, Sendable {
        let creation: StableID
        let callable: StableID
    }

    struct Frame: Hashable, Sendable {
        let statement: Int
        let values: [ScriptReceiverFlow.Location: ScriptCallbackValue]
        let initialized: Set<ScriptReceiverFlow.Location>
        let maybeInitialized: Set<ScriptReceiverFlow.Location>
        init(statement: Int, scope: Range<Int>, state: ScriptInvocationEffects.State) {
            self.statement = statement
            values = state.values.filter { scope.contains($0.key.scope.lowerBound) }
            initialized = state.initialized.filter { scope.contains($0.scope.lowerBound) }
            maybeInitialized = state.maybeInitialized.filter { scope.contains($0.scope.lowerBound) }
        }
    }

    enum Progress: Hashable, Sendable {
        case ready(Frame)
        case complete
        case unknown
    }

    case references(Set<Reference>, definite: Bool)
    case progress(Progress)

    static func joined(_ left: Self?, _ right: Self?) -> Self? {
        if left == right {
            return left
        }
        switch (left, right) {
        case let (.references(lhs, exactLHS), .references(rhs, exactRHS)):
            return .references(lhs.union(rhs), definite: exactLHS && exactRHS)
        case let (.references(references, _), nil), let (nil, .references(references, _)):
            return .references(references, definite: false)
        case (.progress, _), (_, .progress):
            return .progress(.unknown)
        default:
            return nil
        }
    }
}

extension ScriptReceiverFlow {
    static func iteratorReceiver(in node: SyntaxNode) -> SyntaxNode? {
        guard let callee = node.firstChild(fieldName: "function"), callee.kind == "member_expression",
              callee.firstChild(fieldName: "property")?.text == "next"
        else { return nil }
        return callee.firstChild(fieldName: "object")
    }

    func iteratorBodies(for value: ScriptCallbackValue?) -> [SyntaxNode] {
        guard case let .references(iterators, _) = value?.iterator else { return [] }
        let callables = Set(iterators.map(\.callable))
        return callables.sorted().compactMap { callableNodes[$0]?.firstChild(fieldName: "body") }
    }

    /// Iterator facts share the ordinary range and branch joins. These names cannot be written in source.
    private static let iteratorPrefix = "\0iterator:"
    private static let iteratorResultPrefix = iteratorPrefix + "result:"

    static func isIteratorLocation(_ location: Location) -> Bool {
        isIteratorBindingName(location.name)
    }

    static func isIteratorResult(_ location: Location) -> Bool {
        location.name.hasPrefix(iteratorResultPrefix)
    }

    static func isIteratorBindingName(_ name: String) -> Bool {
        name.hasPrefix(iteratorPrefix)
    }

    func iteratorLocation(_ reference: ScriptIteratorFact.Reference) -> Location {
        Location(
            name: Self.iteratorPrefix + reference.creation.rawValue + ":" + reference.callable.rawValue,
            scope: analysisScope
        )
    }

    func iteratorResultLocation(_ id: StableID) -> Location {
        Location(name: Self.iteratorResultPrefix + id.rawValue, scope: analysisScope)
    }
}

extension ScriptInvocationEffects {
    mutating func recordIterators(createdBy closure: SyntaxNode, at node: SyntaxNode, in outcomes: inout [Path]) {
        guard Self.isAsync(closure), Self.isGenerator(closure) else { return }
        let reference = ScriptIteratorFact.Reference(creation: node.id, callable: closure.id)
        let location = flow.iteratorLocation(reference)
        for index in outcomes.indices {
            guard let frame = outcomes[index].state.iteratorFrame,
                  case .returned = outcomes[index].exit
            else { continue }
            // In a loop two allocations can share the same source site.
            let progress: ScriptIteratorFact.Progress = capture(location, in: outcomes[index].state) == nil
                ? .ready(frame) : .unknown
            recordIterator(.progress(progress), at: location, site: node.id, state: &outcomes[index].state)
            recordIterator(
                .references([reference], definite: true),
                at: flow.iteratorResultLocation(node.id),
                site: node.id,
                state: &outcomes[index].state
            )
        }
    }

    private mutating func recordIterator(
        _ fact: ScriptIteratorFact, at location: Location, site: StableID, state: inout State
    ) {
        applyWrite(
            Mutation(location: location, hint: .init(), callback: .init(truth: .truthy, iterator: fact), site: site),
            definite: false,
            to: &state
        )
    }

    mutating func advanceIterator(
        _ receiver: ScriptCallbackValue?, at node: SyntaxNode, state: inout State, context: Context
    ) -> Bool? {
        guard case let .references(iterators, definite) = receiver?.iterator else { return nil }
        flushThrows()
        let awaited = context.mode == .completion
            && (context.awaiting.contains(node.id) || flow.awaitedCalls.contains(node.id))
        let followed = context.mode == .completion && context.returning.contains(node.id) && !context.hasFinalizer
        let completes = awaited || followed
        let only = definite && iterators.count == 1
        var paths = only ? [] : [Path(exit: .normal, state: state)]
        for iterator in iterators.sorted(by: { ($0.creation, $0.callable) < ($1.creation, $1.callable) }) {
            guard let closure = flow.callableNodes[iterator.callable],
                  let body = closure.firstChild(fieldName: "body")
            else { continue }
            let location = flow.iteratorLocation(iterator)
            let proposed = capture(location, in: state)?.iterator
            if only, case let .progress(.ready(frame)) = proposed,
               !context.active.contains(closure.id), context.active.count < 16,
               let sequence = Self.iteratorStatements(in: body)
            {
                var nested = Context(
                    active: context.active.union([closure.id]), mode: completes ? .completion : .synchronousPrefix
                )
                nested.deferredScope = context.deferredScope
                paths += advance(
                    sequence,
                    frame: frame,
                    scope: body.range.utf16Range,
                    location: location,
                    at: node,
                    from: state,
                    context: nested
                )
            } else {
                var widened = state
                if proposed != .progress(.complete) {
                    widen([body], state: &widened)
                    recordIterator(.progress(.unknown), at: location, site: node.id, state: &widened)
                    if !completes {
                        widened.detached.formUnion(widened.writes.subtracting(state.writes).filter {
                            !ScriptReceiverFlow.isIteratorLocation($0.location)
                        })
                    }
                }
                paths.append(Path(exit: .normal, state: widened))
            }
        }
        let normalized = invocationPaths(
            paths, isAsync: true, awaits: awaited, returnsResult: context.returning.contains(node.id)
        )
        return resume(normalized, state: &state)
    }

    private static func iteratorStatements(in body: SyntaxNode) -> [(node: SyntaxNode, yields: Bool)]? {
        let statements = body.children.filter(Self.isOperand)
        var result: [(SyntaxNode, Bool)] = []
        for statement in statements {
            let yield = statement.kind == "expression_statement" ? statement.children.first(where: Self.isOperand) : nil
            let boundary = yield?.kind == "yield_expression" && yield?.children
                .contains(where: { $0.kind == "*" }) == false
            var pending = [statement]
            while let part = pending.popLast() {
                if ScriptReceiverFlow.callables.contains(part.kind) {
                    continue
                }
                if part.kind == "yield_expression", !boundary || part.id != yield?.id {
                    return nil
                }
                pending.append(contentsOf: part.children.filter(Self.isOperand))
            }
            result.append((statement, boundary))
        }
        return result
    }

    private mutating func advance(
        _ sequence: [(node: SyntaxNode, yields: Bool)],
        frame: ScriptIteratorFact.Frame,
        scope: Range<Int>,
        location: Location,
        at node: SyntaxNode,
        from state: State,
        context: Context
    ) -> [Path] {
        let begin = stopCheckpoint()
        let callerControls = controls
        controls = []
        var result = state
        result.values.merge(frame.values) { _, local in local }
        result.initialized.formUnion(frame.initialized)
        result.maybeInitialized.formUnion(frame.maybeInitialized)
        var progress = ScriptIteratorFact.Progress.complete
        var fallsThrough = true
        var current = frame.statement
        for index in frame.statement ..< sequence.count {
            current = index
            let statement = sequence[index]
            if !visit(statement.node, state: &result, context: context) {
                fallsThrough = false
                break
            }
            if statement.yields {
                progress = .ready(.init(statement: index + 1, scope: scope, state: result))
                break
            }
        }
        var paths = takeStops(from: begin)
        controls = callerControls
        if fallsThrough {
            paths.append(Path(exit: .normal, state: result))
        }
        for index in paths.indices {
            var path = paths[index]
            if case let .suspended(site) = path.exit {
                var pending = path.state
                let statement = sequence[current]
                var roots = Self.possibleSuffix(of: statement.node, after: site.offset)
                if !statement.yields {
                    for later in sequence.dropFirst(current + 1) {
                        roots.append(later.node)
                        if later.yields {
                            break
                        }
                    }
                }
                widen(roots, state: &pending)
                path.state.detached.formUnion(pending.writes.subtracting(path.state.writes).filter {
                    !ScriptReceiverFlow.isIteratorLocation($0.location)
                })
            }
            let position: ScriptIteratorFact.Progress = if path.exit == .normal {
                progress
            } else {
                path.exit.isSuspended ? .unknown : .complete
            }
            recordIterator(.progress(position), at: location, site: node.id, state: &path.state)
            path.state.values = path.state.values.filter { !scope.contains($0.key.scope.lowerBound) }
            path.state.initialized = path.state.initialized.filter { !scope.contains($0.scope.lowerBound) }
            path.state.maybeInitialized = path.state.maybeInitialized.filter { !scope.contains($0.scope.lowerBound) }
            paths[index] = path
        }
        return paths
    }
}

private extension ScriptInvocationEffects.Exit {
    var isSuspended: Bool {
        if case .suspended = self {
            return true
        }
        return false
    }
}
