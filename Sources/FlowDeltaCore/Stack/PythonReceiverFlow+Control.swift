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
        }
        var exhausted: [Bindings] = []
        var breaks: [Bindings] = []
        if let condition, truth == false {
            visit(condition, in: region, state: &state)
            exhausted.append([:])
        } else {
            let result = visitLoopBody(body, for: node, in: region, state: &state)
            breaks = result.exits.breaks
            if truth != true {
                exhausted = [result.entry] + result.exits.continues
                if let backEdge = result.backEdge {
                    exhausted.append(backEdge)
                }
            }
        }
        if let alternative = node.firstChild(fieldName: "alternative"), !exhausted.isEmpty {
            let elseRegion = region.ending(at: alternative.range.end.utf16Offset)
            let entry = joinedBranches(exhausted, in: state)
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
        var updates = Dictionary(uniqueKeysWithValues: writes.map { ($0, State.unknown) })
        var entry: Bindings = [:]
        let bodyRegion = region.ending(at: body.range.end.utf16Offset)
        if let source = node.firstChild(fieldName: "right"), let target = node.firstChild(fieldName: "left") {
            let element = target.kind == "identifier" ? valueHint(source).iteration?.first.flatMap(\.self) : nil
            for name in Self.pattern(target) {
                updates[name] = element.map { .type(ReceiverTypeHint(type: $0)) }
                    ?? (state[name] == .unbound && !writes.contains(name) ? .variable : .unknown)
            }
            apply(updates, from: body.range.start.utf16Offset, in: bodyRegion, to: &state)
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
            remaining = fallthroughs.isEmpty ? nil : joinedBranches(fallthroughs, in: state)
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
        for child in node.children where child.isNamed && child.range.end <= body.range.start {
            visit(child, in: region, state: &state)
        }
        let loop = loops.last.flatMap { $0.scope == region.scope ? $0 : nil }
        let oldBreaks = loop?.breaks.count ?? 0
        let oldContinues = loop?.continues.count ?? 0
        let bodyRegion = region.ending(at: body.range.end.utf16Offset)
        var normal = evaluate(body, in: bodyRegion, state: &state)
        let possibleWrites = Self.lexicalNames(in: body).writes
        let exceptional = Dictionary(uniqueKeysWithValues: possibleWrites.map { ($0, State.unknown) })
        if node.kind == "with_statement" {
            merge([normal ?? [:], exceptional], at: node.range.end.utf16Offset, in: region, into: &state)
            return true
        }
        if let entry = normal, let alternative = node.children.first(where: { $0.kind == "else_clause" }) {
            let section = region.ending(at: alternative.range.end.utf16Offset)
            normal = evaluate(alternative, in: section, startingWith: entry, state: &state)
        }
        var outputs = normal.map { [$0] } ?? []
        var unwinding = [exceptional]
        for handler in node.children where handler.kind == "except_clause" || handler.kind == "except_group_clause" {
            let section = region.ending(at: handler.range.end.utf16Offset)
            let before = (loops.last?.breaks.count ?? 0, loops.last?.continues.count ?? 0)
            let aliases = Self.exceptionAliases(in: handler)
            let cleared = Dictionary(uniqueKeysWithValues: aliases.map { ($0, State.unknown) })
            let result = evaluateHandler(handler, in: section, startingWith: exceptional, state: &state)
            if let normal = result.normal {
                outputs.append(normal.merging(cleared) { _, last in last })
            }
            unwinding += result.abrupt.map { $0.merging(cleared) { _, last in last } }
            if !aliases.isEmpty {
                if let index = loops.indices.last, loops[index].scope == region.scope {
                    for exit in before.0 ..< loops[index].breaks.count {
                        loops[index].breaks[exit].merge(cleared) { _, last in last }
                    }
                    for exit in before.1 ..< loops[index].continues.count {
                        loops[index].continues[exit].merge(cleared) { _, last in last }
                    }
                }
                unwinding.append(exceptional.merging(cleared) { _, last in last })
            }
        }
        if let finalizer = node.children.first(where: { $0.kind == "finally_clause" }) {
            outputs = visitFinally(
                finalizer,
                in: region,
                continuing: outputs,
                unwinding: unwinding,
                earlierExits: (oldBreaks, oldContinues),
                state: &state
            )
        }
        merge(outputs, at: node.range.end.utf16Offset, in: region, into: &state)
        return !outputs.isEmpty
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
        unwinding: [Bindings],
        earlierExits: (breaks: Int, continues: Int),
        state: inout Bindings
    ) -> [Bindings] {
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
        let inputs = continuing + unwinding + priorBreaks.map(atTry) + priorContinues.map(atTry)
        let entry = joinedBranches(inputs, in: state)
        _ = evaluate(finalizer, in: section, startingWith: entry, state: &state)
        let current = state
        var transfers: [Bindings: Bindings] = [:]
        var terminated: Set<Bindings> = []
        func transfer(_ input: Bindings) -> Bindings? {
            if terminated.contains(input) {
                return nil
            }
            if let cached = transfers[input] {
                return cached
            }
            let result = finalizerTransfer(finalizer, in: section, startingWith: input, state: current)
            if let result {
                transfers[input] = result
            } else {
                terminated.insert(input)
            }
            return result
        }
        let continuingOutputs = continuing.compactMap(transfer)
        if let index = activeLoop {
            let endBreaks = earlierExits.breaks + priorBreaks.count
            let endContinues = earlierExits.continues + priorContinues.count
            let breaks = priorBreaks.map(atTry).compactMap(transfer)
            let continues = priorContinues.map(atTry).compactMap(transfer)
            func fromLoop(_ delta: Bindings) -> Bindings {
                loopEntry.merging(delta) { _, last in last }
            }
            loops[index].breaks.replaceSubrange(earlierExits.breaks ..< endBreaks, with: breaks.map(fromLoop))
            loops[index].continues.replaceSubrange(
                earlierExits.continues ..< endContinues, with: continues.map(fromLoop)
            )
        }
        return continuingOutputs
    }

    fileprivate struct TransferKey: Hashable {
        let finalizer: StableID
        let scope: Range<Int>
        let through: Int
        let input: Bindings
    }

    fileprivate enum Transfer {
        case continuing(Bindings)
        case terminated
    }

    /// An isolated replay can contain another finalizer. Share the cache across all those replays.
    final class Transfers {
        fileprivate var names: [StableID: Set<String>] = [:]
        fileprivate var results: [TransferKey: Transfer] = [:]
    }

    /// Replay the finalizer on one incoming path without publishing path-specific bindings at its source offsets.
    func finalizerTransfer(
        _ node: SyntaxNode, in region: Region, startingWith updates: Bindings, state: Bindings
    ) -> Bindings? {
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
        let key = TransferKey(finalizer: node.id, scope: region.scope, through: region.through, input: input)
        let transfer: Transfer
        if let cached = transfers.results[key] {
            transfer = cached
        } else {
            var isolated = isolatedForFinalizer()
            isolated.record(input, from: node.range.start.utf16Offset, in: region)
            transfer = isolated.evaluate(node, in: region, state: &input).map(Transfer.continuing) ?? .terminated
            transfers.results[key] = transfer
        }
        switch transfer {
        case let .continuing(writes):
            return updates.merging(writes) { _, last in last }
        case .terminated:
            return nil
        }
    }
}
