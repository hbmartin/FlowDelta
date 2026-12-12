extension PythonReceiverFlow {
    mutating func visitIf(_ node: SyntaxNode, in region: Region, state: inout Bindings) -> Bool {
        var branches: [Bindings] = []
        let start = checkpoint(in: region)
        var hasFallthrough = true
        for clause in [node] + node.children.filter({ $0.fieldName == "alternative" }) where hasFallthrough {
            let condition = clause.firstChild(fieldName: "condition")
            if let condition {
                visit(condition, in: region.ending(at: node.range.end.utf16Offset), state: &state)
            }
            let truth = condition.flatMap(Self.constantTruth(of:))
            if truth == false {
                continue
            }
            hasFallthrough = condition != nil && truth != true
            guard let body = clause.firstChild(fieldName: "consequence") ?? clause.firstChild(fieldName: "body")
            else { continue }
            let branchRegion = region.ending(at: body.range.end.utf16Offset)
            if let branch = evaluate(body, in: branchRegion, state: &state) {
                branches.append(changes(since: start, in: state).merging(branch) { _, last in last })
            }
        }
        if hasFallthrough {
            branches.append(changes(since: start, in: state))
        }
        restore(start, state: &state)
        merge(branches, at: node.range.end.utf16Offset, in: region, into: &state)
        return !branches.isEmpty
    }

    mutating func visitLoop(_ node: SyntaxNode, in region: Region, state: inout Bindings) -> Bool {
        guard let body = node.firstChild(fieldName: "body") else { return true }
        let source = node.firstChild(fieldName: "right")
        let condition = node.firstChild(fieldName: "condition")
        let truth = condition.flatMap(Self.constantTruth(of:))
        if let source {
            visit(source, in: region, state: &state)
            let kind: PythonExecutionKind = node.children.contains { $0.kind == "async" }
                ? .asyncGenerator : .generator
            consumeIterator(source, kind: kind, at: source, in: region, state: &state)
        }
        var exhausted: [Bindings] = []
        var breaks: [Bindings] = []
        if let condition, truth == false {
            visit(condition, in: region, state: &state)
            exhausted.append([:])
        } else {
            let result = visitLoopBody(body, for: node, in: region, state: &state)
            breaks = result.exits.breaks
            if source != nil {
                let backEdges = result.exits.continues + (result.backEdge.map { [$0] } ?? [])
                forward(backEdges.map { AbruptExit(kind: .raising(nil), delta: $0) }, in: region, state: state)
            }
            if truth != true {
                exhausted = [result.entry] + result.exits.continues
                if let backEdge = result.backEdge {
                    exhausted.append(backEdge)
                }
            }
        }
        if let alternative = node.firstChild(fieldName: "alternative"), !exhausted.isEmpty {
            let elseRegion = region.ending(at: alternative.range.end.utf16Offset)
            let entry = joinedBranches(exhausted, in: state, at: alternative.range.start.utf16Offset)
            exhausted = evaluate(alternative, in: elseRegion, startingWith: entry, state: &state).map { [$0] } ?? []
        }
        let continuing = breaks + exhausted
        merge(continuing, at: node.range.end.utf16Offset, in: region, into: &state)
        return !continuing.isEmpty
    }

    private mutating func visitLoopBody(
        _ body: SyntaxNode, for node: SyntaxNode, in region: Region, state: inout Bindings
    ) -> (entry: Bindings, backEdge: Bindings?, exits: LoopExits) {
        let start = checkpoint(in: region)
        let writes = Self.lexicalNames(in: body).writes
        let updates = Dictionary(uniqueKeysWithValues: writes.map { ($0, State.unknown) })
        var entry: Bindings = [:]
        let bodyRegion = region.ending(at: body.range.end.utf16Offset)
        if let source = node.firstChild(fieldName: "right"), let target = node.firstChild(fieldName: "left") {
            let element = target.kind == "identifier" ? valueHint(source).iteration?.first.flatMap(\.self) : nil
            var bound: Bindings = [:]
            for name in Self.pattern(target) {
                bound[name] = element.map { .type(ReceiverTypeHint(type: $0)) }
                    ?? (state[name] == .unbound && !writes.contains(name) ? .variable : .unknown)
            }
            apply(updates, from: body.range.start.utf16Offset, in: bodyRegion, to: &state)
            apply(bound, from: body.range.start.utf16Offset, in: bodyRegion, to: &state)
        } else if let condition = node.firstChild(fieldName: "condition") {
            let conditionRegion = region.ending(at: body.range.end.utf16Offset)
            apply(updates, from: condition.range.start.utf16Offset, in: conditionRegion, to: &state)
            visit(condition, in: conditionRegion, state: &state)
            entry = changes(since: start, in: state)
        }
        loops.append(LoopExits(scope: region.scope, checkpoint: start))
        let backEdge = visit(body, in: bodyRegion, state: &state) ? changes(since: start, in: state) : nil
        let exits = loops.removeLast()
        restore(start, state: &state)
        return (entry, backEdge, exits)
    }

    mutating func visitMatch(_ node: SyntaxNode, in region: Region, state: inout Bindings) -> Bool {
        guard let body = node.firstChild(fieldName: "body") else { return true }
        for child in node.children where child.isNamed && child.id != body.id {
            visit(child, in: region, state: &state)
        }
        var outputs: [Bindings] = []
        var remaining: Bindings? = [:]
        for item in body.children where item.kind == "case_clause" {
            guard let entry = remaining else { break }
            let start = checkpoint(in: region)
            let caseRegion = region.ending(at: item.range.end.utf16Offset)
            apply(entry, from: item.range.start.utf16Offset, in: caseRegion, to: &state)
            let patterns = item.children.filter { $0.kind == "case_pattern" }
            let captures = Set(patterns.flatMap(Self.matchCaptures))
            let captureEnd = patterns.last?.range.end.utf16Offset ?? item.range.start.utf16Offset
            apply(
                Dictionary(uniqueKeysWithValues: captures.map { ($0, .unknown) }),
                from: captureEnd,
                in: caseRegion,
                to: &state
            )
            let guardNode = item.firstChild(fieldName: "guard")
            if let guardNode {
                visit(guardNode, in: caseRegion, state: &state)
            }
            let condition = guardNode?.children.first(where: \.isNamed)
            let truth = condition.flatMap(Self.constantTruth(of:))
            let guardFailure = guardNode != nil && truth != true ? changes(since: start, in: state) : nil
            if truth != false, let suite = item.firstChild(fieldName: "consequence"),
               visit(suite, in: caseRegion, state: &state)
            {
                outputs.append(changes(since: start, in: state))
            }
            restore(start, state: &state)
            let miss = patterns.contains(where: Self.irrefutablePattern) ? nil : entry
            let fallthroughs = [miss, guardFailure].compactMap(\.self)
            remaining = fallthroughs.isEmpty ? nil
                : joinedBranches(fallthroughs, in: state, at: item.range.end.utf16Offset)
        }
        if let remaining {
            outputs.append(remaining)
        }
        merge(outputs, at: node.range.end.utf16Offset, in: region, into: &state)
        return !outputs.isEmpty
    }

    private static func irrefutablePattern(_ node: SyntaxNode) -> Bool {
        switch node.kind {
        case "case_pattern", "as_pattern":
            node.text == "_" || node.children.first(where: \.isNamed).map(irrefutablePattern) == true
        case "dotted_name":
            node.children.filter(\.isNamed).count == 1
        case "union_pattern":
            node.children.filter(\.isNamed).contains(where: irrefutablePattern)
        default:
            false
        }
    }

    mutating func visitProtectedSuite(_ node: SyntaxNode, in region: Region, state: inout Bindings) -> Bool {
        guard let body = node.firstChild(fieldName: "body") else {
            return visitChildrenAndWrites(of: node, in: region, state: &state)
        }
        if node.kind == "with_statement", let clause = node.children.first(where: { $0.kind == "with_clause" }) {
            let items = clause.children.filter { $0.kind == "with_item" }
            return visitWith(items, body: body, endingAt: node.range.end.utf16Offset, in: region, state: &state)
        }
        for child in node.children where child.isNamed && child.range.end <= body.range.start {
            visit(child, in: region, state: &state)
        }
        let loop = loops.last.flatMap { $0.scope == region.scope ? $0 : nil }
        let oldBreaks = loop?.breaks.count ?? 0
        let oldContinues = loop?.continues.count ?? 0
        let bodyRegion = region.ending(at: body.range.end.utf16Offset)
        let outcome = evaluateAbrupt(body, in: bodyRegion, state: &state)
        var exits = outcome.abrupt.filter { $0.kind == .returning }
        var raised = outcome.abrupt.filter { $0.kind != .returning }
        var normal = outcome.normal
        if let entry = normal, let alternative = node.children.first(where: { $0.kind == "else_clause" }) {
            let section = region.ending(at: alternative.range.end.utf16Offset)
            let result = evaluateAbrupt(alternative, in: section, startingWith: entry, state: &state)
            normal = result.normal
            exits += result.abrupt
        }
        var outputs = normal.map { [$0] } ?? []
        for handler in node.children where handler.kind == "except_clause" || handler.kind == "except_group_clause" {
            let matching = raised.filter { matchesException($0.kind, handler: handler) != false }
            raised.removeAll { matchesException($0.kind, handler: handler) == true }
            guard !matching.isEmpty else { continue }
            let input = joinedBranches(matching.map(\.delta), in: state, at: handler.range.start.utf16Offset)
            let types = Set(matching.compactMap { exit -> String? in
                if case let .raising(type) = exit.kind {
                    return type
                }
                return nil
            })
            let exact = types.count == 1 && matching.allSatisfy { $0.kind != .raising(nil) } ? types.first : nil
            let loopCounts = (loops.last?.breaks.count ?? 0, loops.last?.continues.count ?? 0)
            let section = region.ending(at: handler.range.end.utf16Offset)
            handledExceptions.append(exact)
            let result = evaluateAbrupt(handler, in: section, startingWith: input, state: &state)
            handledExceptions.removeLast()

            let aliases = Self.exceptionAliases(in: handler)
            let cleared = Dictionary(uniqueKeysWithValues: aliases.map { ($0, State.unknown) })
            if let normal = result.normal {
                outputs.append(normal.merging(cleared) { _, newer in newer })
            }
            exits += result.abrupt.map { exit in
                AbruptExit(kind: exit.kind, delta: exit.delta.merging(cleared) { _, newer in newer })
            }
            if !cleared.isEmpty, let index = loops.indices.last, loops[index].scope == region.scope {
                for exit in loopCounts.0 ..< loops[index].breaks.count {
                    loops[index].breaks[exit].merge(cleared) { _, newer in newer }
                }
                for exit in loopCounts.1 ..< loops[index].continues.count {
                    loops[index].continues[exit].merge(cleared) { _, newer in newer }
                }
            }
        }
        exits += raised
        if let finalizer = node.children.first(where: { $0.kind == "finally_clause" }) {
            let result = visitFinally(
                finalizer,
                in: region,
                continuing: outputs,
                unwinding: exits,
                earlierExits: (oldBreaks, oldContinues),
                state: &state
            )
            outputs = result.continuing
            exits = result.abrupt
        }
        forward(exits, in: region, state: state)
        merge(outputs, at: node.range.end.utf16Offset, in: region, into: &state)
        return !outputs.isEmpty
    }

    private struct WithEntry {
        let checkpoint: Int
        let loopCounts: (breaks: Int, continues: Int)
        let loopValues: Bindings
        let cleanup: Bindings
    }

    private mutating func visitWith(
        _ items: [SyntaxNode], body: SyntaxNode, endingAt end: Int, in region: Region, state: inout Bindings
    ) -> Bool {
        let loop = loops.indices.last.flatMap { loops[$0].scope == region.scope ? $0 : nil }
        var entered: [WithEntry] = []
        var continues = true
        for item in items {
            guard let value = item.firstChild(fieldName: "value") else { continue }
            let alias = value.firstChild(fieldName: "alias")
            let operand = alias == nil ? value : value.children.first { $0.isNamed && $0.id != alias?.id } ?? value
            guard visit(operand, in: region, state: &state) else {
                continues = false
                break
            }
            let manager = deferredCall(of: operand, in: state)
            if let writes = manager?.writes[.managerEnter] {
                invalidateGlobals(writes, at: item, in: region, state: &state)
            }
            let cleanup = globalWriteDelta(manager?.writes[.managerExit] ?? [], in: region, state: state)
            // A failed entry bypasses `__exit__`, but a generator manager that raises before its yield still runs
            // the finally clauses around it, which its exit phase includes. Target assignment is protected after
            // entry.
            forward([AbruptExit(kind: .raising(nil), delta: cleanup)], in: region, state: state)
            let counts = loop.map { (loops[$0].breaks.count, loops[$0].continues.count) } ?? (0, 0)
            var loopValues: Bindings = [:]
            if let loop {
                let checkpoint = loops[loop].checkpoint
                loopValues = values(at: checkpoint, names: Set(changes(since: checkpoint, in: state).keys))
            }
            entered.append(WithEntry(
                checkpoint: beginAbrupt(in: region),
                loopCounts: counts,
                loopValues: loopValues,
                cleanup: cleanup
            ))
            if let alias, !assignManagerTarget(alias, in: region, state: &state) {
                continues = false
                break
            }
        }
        if continues {
            continues = visit(body, in: region.ending(at: end), state: &state)
        }
        for entry in entered.reversed() {
            let outcome = finishAbrupt(entry.checkpoint, continues: continues, state: &state)
            continues = leaveManager(outcome, entry: entry, loop: loop, at: end, in: region, state: &state)
        }
        return continues
    }

    private mutating func assignManagerTarget(_ target: SyntaxNode, in region: Region, state: inout Bindings) -> Bool {
        switch target.kind {
        case "identifier":
            let prior = state[target.text]
            let value: State = prior == .unbound || prior == .variable ? .variable : .unknown
            apply([target.text: value], from: target.range.end.utf16Offset, in: region, to: &state)
        case "attribute", "subscript":
            return visit(target, in: region, state: &state)
        default:
            if ["list", "list_pattern", "tuple", "tuple_pattern", "pattern_list"].contains(target.kind) {
                forward([AbruptExit(kind: .raising(nil), delta: [:])], in: region, state: state)
            }
            for child in target.children where child.isNamed {
                if !assignManagerTarget(child, in: region, state: &state) {
                    return false
                }
            }
        }
        return true
    }

    private mutating func leaveManager(
        _ outcome: SuiteOutcome, entry: WithEntry, loop: Int?, at end: Int, in region: Region, state: inout Bindings
    ) -> Bool {
        let failed = AbruptExit(kind: .raising(nil), delta: [:])
        let abrupt = outcome.abrupt.map {
            AbruptExit(kind: $0.kind, delta: $0.delta.merging(entry.cleanup) { _, newer in newer })
        }
        let raised = abrupt.filter { $0.kind != .returning }
        let normal = outcome.normal.map { [$0.merging(entry.cleanup) { _, newer in newer }] } ?? []
        let exiting = normal + abrupt.map(\.delta)
        // __exit__ may replace any incoming exit with an exception.
        forward(abrupt + exiting.map { failed.after($0) }, in: region, state: state)
        if let loop {
            for index in entry.loopCounts.breaks ..< loops[loop].breaks.count {
                loops[loop].breaks[index].merge(entry.cleanup) { _, newer in newer }
            }
            for index in entry.loopCounts.continues ..< loops[loop].continues.count {
                loops[loop].continues[index].merge(entry.cleanup) { _, newer in newer }
            }
            let leaving = loops[loop].breaks.dropFirst(entry.loopCounts.breaks)
                + loops[loop].continues.dropFirst(entry.loopCounts.continues)
            let errors = leaving.map { failed.after(entry.loopValues.merging($0) { _, last in last }) }
            forward(errors, in: region, state: state)
        }
        // A successful manager exit may also suppress a body exception.
        let continuing = normal + raised.map(\.delta)
        merge(continuing, at: end, in: region, into: &state)
        return !continuing.isEmpty
    }

    private func matchesException(_ exit: ExitKind, handler: SyntaxNode) -> Bool? {
        guard case let .raising(raised) = exit else { return false }
        guard handler.kind == "except_clause" else { return nil }
        guard let type = handler.firstChild(fieldName: "value") else { return true }
        return matchesException(raised, expression: type)
    }

    private func matchesException(_ raised: String?, expression: SyntaxNode) -> Bool? {
        switch expression.kind {
        case "tuple", "parenthesized_expression":
            let answers = expression.children.filter(\.isNamed).map { matchesException(raised, expression: $0) }
            if answers.contains(true) {
                return true
            }
            return answers.contains(nil) ? nil : false
        case "as_pattern":
            guard let type = expression.children.first(where: \.isNamed) else { return nil }
            return matchesException(raised, expression: type)
        default:
            guard let target = builtinException(expression) else { return nil }
            guard var current = raised else { return target == "BaseException" ? true : nil }
            while !current.isEmpty {
                if current == target {
                    return true
                }
                current = Self.builtinExceptionParents[current] ?? ""
            }
            return false
        }
    }

    static func exceptionAliases(in handler: SyntaxNode) -> Set<String> {
        let targets = handler.children.filter { $0.kind == "as_pattern" }.flatMap(Self.targets(of:))
        let alias = handler.firstChild(fieldName: "alias").map(Self.pattern) ?? []
        return Set(targets + alias)
    }

    private mutating func visitFinally(
        _ finalizer: SyntaxNode,
        in region: Region,
        continuing: [Bindings],
        unwinding: [AbruptExit],
        earlierExits: (breaks: Int, continues: Int),
        state: inout Bindings
    ) -> (continuing: [Bindings], abrupt: [AbruptExit]) {
        let section = region.ending(at: finalizer.range.end.utf16Offset)
        let activeLoop = loops.indices.last.flatMap { loops[$0].scope == region.scope ? $0 : nil }
        let priorBreaks = activeLoop.map { Array(loops[$0].breaks.dropFirst(earlierExits.breaks)) } ?? []
        let priorContinues = activeLoop.map { Array(loops[$0].continues.dropFirst(earlierExits.continues)) } ?? []
        // Loop exits are deltas from the loop header. The state here is the entry to the try.
        let loopCheckpoint = activeLoop.map { loops[$0].checkpoint }
        let loopEntry = loopCheckpoint.map { changes(since: $0, in: state) } ?? [:]
        let priorValues = loopCheckpoint.map { values(at: $0, names: Set(loopEntry.keys)) } ?? [:]
        func atTry(_ exit: Bindings) -> Bindings {
            priorValues.merging(exit) { _, last in last }
        }
        let inputs = continuing + unwinding.map(\.delta) + priorBreaks.map(atTry) + priorContinues.map(atTry)
        let entry = joinedBranches(inputs, in: state, at: finalizer.range.start.utf16Offset)
        let enclosingException = handledExceptions.last.flatMap(\.self)
        func activeException(for kind: ExitKind) -> String? {
            if case let .raising(type) = kind {
                return type
            }
            return enclosingException
        }
        var contexts = Set(unwinding.map { activeException(for: $0.kind) })
        if !continuing.isEmpty || !priorBreaks.isEmpty || !priorContinues.isEmpty {
            contexts.insert(enclosingException)
        }
        let mergedException = contexts.count == 1 ? contexts.first.flatMap(\.self) : nil
        handledExceptions.append(contexts.isEmpty ? enclosingException : mergedException)
        _ = evaluateAbrupt(finalizer, in: section, startingWith: entry, state: &state)
        handledExceptions.removeLast()
        let current = state
        var abrupt: [AbruptExit] = []
        func transfer(_ input: Bindings, active: String?) -> Bindings? {
            let result = finalizerTransfer(finalizer, in: section, startingWith: input, state: current, active: active)
            abrupt += result.abrupt
            return result.normal
        }
        let continuingOutputs = continuing.compactMap { transfer($0, active: enclosingException) }
        for exit in unwinding {
            if let normal = transfer(exit.delta, active: activeException(for: exit.kind)) {
                abrupt.append(AbruptExit(kind: exit.kind, delta: normal))
            }
        }
        if let index = activeLoop {
            let endBreaks = earlierExits.breaks + priorBreaks.count
            let endContinues = earlierExits.continues + priorContinues.count
            let breaks = priorBreaks.map(atTry).compactMap { transfer($0, active: enclosingException) }
            let continues = priorContinues.map(atTry).compactMap { transfer($0, active: enclosingException) }
            func fromLoop(_ delta: Bindings) -> Bindings {
                loopEntry.merging(delta) { _, last in last }
            }
            loops[index].breaks.replaceSubrange(earlierExits.breaks ..< endBreaks, with: breaks.map(fromLoop))
            loops[index].continues.replaceSubrange(
                earlierExits.continues ..< endContinues, with: continues.map(fromLoop)
            )
        }
        return (continuingOutputs, abrupt)
    }

    fileprivate struct TransferKey: Hashable {
        let finalizer: StableID
        let scope: Range<Int>
        let through: Int
        let input: Bindings
        let handledException: String?
    }

    /// An isolated replay can contain another finalizer. Share the cache across all those replays.
    final class Transfers {
        fileprivate var names: [StableID: Set<String>] = [:]
        fileprivate var results: [TransferKey: SuiteOutcome] = [:]
        var scopeBodies: [Range<Int>: SyntaxNode] = [:]
        var comprehensionInputs: [StableID: Set<String>] = [:]
        var comprehensionEffects: [ComprehensionInput: Set<String>] = [:]
        var activeComprehensions: Set<StableID> = []
        var callableWrites: [Range<Int>: [String: Set<String>]] = [:]
    }

    private static func comprehensionInputs(of value: State) -> [String] {
        guard case let .deferred(call) = value else { return [] }
        return call.comprehensions.flatMap(\.inputs)
    }

    /// Replay the finalizer on one incoming path without publishing path-specific bindings at its source offsets.
    func finalizerTransfer(
        _ node: SyntaxNode, in region: Region, startingWith updates: Bindings, state: Bindings, active: String?
    ) -> SuiteOutcome {
        let names: Set<String>
        if let cached = transfers.names[node.id] {
            names = cached
        } else {
            names = Self.identifiers(in: node)
            transfers.names[node.id] = names
        }
        var input = names.reduce(into: Bindings()) { selected, name in
            selected[name] = updates[name] ?? state[name]
        }
        // A generator the finalizer advances reads its own inputs when it runs.
        var reached = input.values.flatMap(Self.comprehensionInputs(of:))
        while let name = reached.popLast() {
            guard input[name] == nil, let value = updates[name] ?? state[name] else { continue }
            input[name] = value
            reached += Self.comprehensionInputs(of: value)
        }
        let key = TransferKey(
            finalizer: node.id,
            scope: region.scope,
            through: region.through,
            input: input,
            handledException: active
        )
        let transfer: SuiteOutcome
        if let cached = transfers.results[key] {
            transfer = cached
        } else {
            var isolated = isolatedForFinalizer()
            isolated.handledExceptions.append(active)
            isolated.record(input, from: node.range.start.utf16Offset, in: region)
            transfer = isolated.evaluateAbrupt(node, in: region, state: &input)
            transfers.results[key] = transfer
        }
        return SuiteOutcome(
            normal: transfer.normal.map { updates.merging($0) { _, newer in newer } },
            abrupt: transfer.abrupt.map { $0.after(updates) }
        )
    }
}
