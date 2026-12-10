/// Iterators change position outside `.next()` too. `.return()` finishes one. Code the replay
/// cannot follow, such as an unknown callee or a loop over the iterator, may advance it any number
/// of times, so its position becomes uncertain and any part of its body may run.
extension ScriptReceiverFlow {
    mutating func consumeIterators(at node: SyntaxNode, closures: [SyntaxNode], in context: Context) {
        guard hasAsyncIterators else { return }
        var escaping: [ScriptIteratorFact.Reference] = []
        if let callee = node.firstChild(fieldName: "function"), callee.kind == "member_expression",
           let method = callee.firstChild(fieldName: "property")?.text, method == "return" || method == "throw",
           case let .references(references, exact) = callbackValue(of: callee.firstChild(fieldName: "object")).iterator
        {
            let finished = method == "return" ? references.filter { !mayResumeAfterReturn($0) } : []
            let writes = finished.map { reference in
                progressWrite(.complete(), for: reference, at: node)
            }
            let definite: Set<StableID> = exact && references.count == 1 && finished.count == 1 ? [node.id] : []
            publishCallbackWrites(writes, definite: definite, after: node, in: context)
            escaping += references.subtracting(finished)
        }
        let direct = callbackValue(of: node.firstChild(fieldName: "function"))
        if !closures.contains(where: { direct.targets.contains($0.id) }) {
            for operand in Self.invocationArguments(in: node) {
                if case let .references(references, _) = callbackValue(of: operand).iterator {
                    escaping += references
                }
            }
        }
        escape(escaping, after: node, in: context)
    }

    mutating func consumeLoopSource(of loop: SyntaxNode, in context: Context) {
        guard hasAsyncIterators, loop.kind == "for_in_statement", let source = loop.firstChild(fieldName: "right"),
              case let .references(references, _) = callbackValue(of: source).iterator
        else { return }
        escape(Array(references), after: source, in: context)
    }

    private mutating func escape(
        _ references: [ScriptIteratorFact.Reference], after node: SyntaxNode, in context: Context
    ) {
        var writes: [Mutation] = []
        for reference in Set(references).sorted(by: { ($0.creation, $0.callable) < ($1.creation, $1.callable) }) {
            guard let body = callableNodes[reference.callable]?.firstChild(fieldName: "body") else { continue }
            let location = iteratorLocation(reference)
            let current = binding(location.name, at: node.range.end.utf16Offset, in: location.scope)?
                .scriptCallback.iterator
            let progress: ScriptIteratorFact.Progress? = if case let .progress(progress) = current {
                progress
            } else {
                nil
            }
            if case .complete = progress {
                continue
            }
            var replay = ScriptInvocationEffects(flow: self, node: node)
            var state = ScriptInvocationEffects.State(values: [:])
            replay.widen([body], state: &state)
            let bodyWrites = state.writes.filter {
                !body.range.utf16Range.contains($0.location.scope.lowerBound) && !Self.isIteratorLocation($0.location)
            }
            writes += bodyWrites
            let deferred = (progress?.deferred ?? []).union(bodyWrites)
            writes.append(progressWrite(.uncertain(progress?.frame, deferred), for: reference, at: node))
        }
        if !writes.isEmpty {
            publishCallbackWrites(writes, definite: [], after: node, in: context)
        }
    }

    private func progressWrite(
        _ progress: ScriptIteratorFact.Progress, for reference: ScriptIteratorFact.Reference, at node: SyntaxNode
    ) -> Mutation {
        Mutation(
            location: iteratorLocation(reference),
            hint: .init(),
            callback: ScriptCallbackValue(truth: .truthy, iterator: .progress(progress)),
            site: node.id
        )
    }

    /// A `finally` can still run code or yield after `.return()`.
    private func mayResumeAfterReturn(_ reference: ScriptIteratorFact.Reference) -> Bool {
        callableNodes[reference.callable]?.firstChild(fieldName: "body")?
            .containsDescendant(where: { $0.kind == "finally_clause" }) ?? true
    }
}
