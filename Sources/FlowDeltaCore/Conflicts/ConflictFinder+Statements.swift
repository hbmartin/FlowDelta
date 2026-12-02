/// The base side of a function both branches change: its graph, def-use edges and, when a branch changes a
/// decision, its control dependence.
struct ConflictBaseFunction {
    /// A use a definition reaches, the number of def-use edges on the way and the symbols they carry.
    struct Reach {
        let node: StableID
        let hops: Int
        let symbols: [String]
    }

    private let graph: ControlFlowGraph?
    private let nodes: [StableID: FlowNode]
    /// Each definition's uses and the symbols they read, sorted by use, then symbol.
    private let uses: [StableID: [(use: StableID, symbol: String)]]
    /// The base graph's control dependence, once `analyzeControl()` ran.
    private(set) var analysis: FlowGraphAnalysis?

    init(_ left: FunctionFlowDelta, _ right: FunctionFlowDelta) {
        graph = left.oldGraph ?? right.oldGraph
        nodes = Dictionary((graph?.nodes ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var uses: [StableID: [(use: StableID, symbol: String)]] = [:]
        for edge in (left.dataFlow?.oldGraph ?? right.dataFlow?.oldGraph)?.edges ?? [] {
            uses[edge.definition, default: []].append((edge.use, edge.symbol))
        }
        self.uses = uses.mapValues { $0.sorted { ($0.use, $0.symbol) < ($1.use, $1.symbol) } }
    }

    /// Computes the base graph's control dependence, which only decisions need.
    mutating func analyzeControl() {
        if analysis == nil {
            analysis = graph.map { FlowGraphAnalysis($0) }
        }
    }

    static let decisionKinds: Set<FlowNodeKind> = [.condition, .switchCase, .catchBlock]

    /// Whether the base node is a decision: a condition, a switch case or a catch dispatch.
    func isDecision(_ id: StableID) -> Bool {
        guard let node = nodes[id] else { return false }
        return Self.decisionKinds.contains(node.kind) && !node.isStructural
    }

    /// The uses `definition` reaches through at most `maxHops` def-use edges, each at its fewest hops, in
    /// breadth-first order. The definition itself is left out.
    func reaches(from definition: StableID, maxHops: Int) -> [Reach] {
        var result: [Reach] = []
        var visited: Set<StableID> = [definition]
        var frontier: [(node: StableID, symbols: [String])] = [(definition, [])]
        var hops = 0
        while hops < maxHops, !frontier.isEmpty {
            hops += 1
            var next: [(node: StableID, symbols: [String])] = []
            for (node, symbols) in frontier {
                for (use, symbol) in uses[node] ?? [] where visited.insert(use).inserted {
                    result.append(Reach(node: use, hops: hops, symbols: symbols + [symbol]))
                    next.append((use, symbols + [symbol]))
                }
            }
            frontier = next
        }
        return result
    }
}

extension ConflictUnit {
    /// The unit as one of its added nodes reads, for a finding about that node.
    func focused(on node: FlowNodeDelta) -> ConflictUnit {
        guard kind == .added, let new = node.new, node.id != nodes.first?.id else { return self }
        return ConflictUnit(
            key: key,
            kind: kind,
            baseNodeID: baseNodeID,
            anchorKey: anchorKey,
            label: new.label,
            location: FlowConflictLocation(
                path: location.path,
                range: ConflictFunctionChanges.span(new.sourceRanges),
                label: new.label,
                state: .added
            ),
            lines: lines,
            nodes: nodes,
            isNoise: isNoise
        )
    }

    /// The added nodes that are not noise.
    var behavioralNodes: [FlowNodeDelta] {
        nodes.filter { $0.noise == nil }
    }
}

extension ConflictFinder {
    /// Pairs the changes the two branches make to one function the base has.
    mutating func findInFunction(left leftFunction: FunctionFlowDelta, right rightFunction: FunctionFlowDelta) {
        let scope = ConflictScope(leftFunction)
        let name = leftFunction.conflictShortName
        let leftChanges = left.changes(of: leftFunction)
        let rightChanges = right.changes(of: rightFunction)
        if leftFunction.entityChange.new == nil || rightFunction.entityChange.new == nil {
            findRemovedFunction(left: leftChanges, right: rightChanges, scope: scope, name: name)
            return
        }
        findSameStatements(left: leftChanges, right: rightChanges, scope: scope, name: name)
        var base = ConflictBaseFunction(leftFunction, rightFunction)
        if (leftChanges.behavioral + rightChanges.behavioral).contains(where: {
            $0.kind != .added && base.isDecision($0.baseNodeID)
        }) {
            base.analyzeControl()
        }
        let sides = [(ConflictBranch.left, leftChanges, rightChanges), (.right, rightChanges, leftChanges)]
        for (branch, first, second) in sides {
            findDataConfluence(branch, definitions: first, uses: second, base: base, scope: scope, name: name)
            findControlConfluence(branch, decisions: first, dependents: second, base: base, scope: scope, name: name)
        }
    }

    /// One finding for a function one branch removes and the other changes, or both remove.
    private mutating func findRemovedFunction(
        left: ConflictFunctionChanges,
        right: ConflictFunctionChanges,
        scope: ConflictScope,
        name: String
    ) {
        guard let functionID = scope.functionID else { return }
        let key = "function:\(functionID.rawValue)"
        func removal(_ changes: ConflictFunctionChanges) -> ConflictEnd {
            let entity = changes.function.entityChange.old
            return ConflictEnd(key: key, location: FlowConflictLocation(
                path: scope.path,
                range: entity?.range,
                label: changes.function.conflictQualifiedName,
                state: .removed
            ))
        }
        let leftRemoves = left.function.entityChange.new == nil
        let rightRemoves = right.function.entityChange.new == nil
        if leftRemoves, rightRemoves {
            record(
                .sameStatement,
                .medium,
                scope: scope,
                pair: ConflictPair(.left, removal(left), removal(right)),
                baseNodeIDs: [],
                prompt: ConflictPrompt.removedFunction(by: nil, function: name)
            )
            coveredFunctions.insert(functionID)
            return
        }
        let remover: ConflictBranch = leftRemoves ? .left : .right
        let other = remover == .left ? right : left
        let changes = other.behavioral.sorted {
            ($0.lines?.lowerBound ?? Int.max, $0.key) < ($1.lines?.lowerBound ?? Int.max, $1.key)
        }
        // With neither a behavioral change nor a new name or header on the other branch, textual overlap still
        // pairs the edits.
        guard let changed = changes.first?.location
            ?? ConflictDeclaration.headerChange(other.function.entityChange)?.location
        else { return }
        let removed = removal(remover == .left ? left : right)
        record(
            .sameStatement,
            .high,
            scope: scope,
            pair: ConflictPair(remover, removed, ConflictEnd(key: key, location: changed)),
            baseNodeIDs: changes.map(\.baseNodeID),
            prompt: ConflictPrompt.removedFunction(by: remover, function: name)
        )
        coveredFunctions.insert(functionID)
    }

    /// Statements both branches modify or remove, and places where both add code.
    private mutating func findSameStatements(
        left: ConflictFunctionChanges,
        right: ConflictFunctionChanges,
        scope: ConflictScope,
        name: String
    ) {
        var rightByNode: [StableID: ConflictUnit] = [:]
        var rightByAnchor: [String: ConflictUnit] = [:]
        for unit in right.behavioral {
            if let anchor = unit.anchorKey {
                rightByAnchor[anchor] = unit
            } else {
                rightByNode[unit.baseNodeID] = unit
            }
        }
        for unit in left.behavioral {
            let match = if let anchor = unit.anchorKey {
                rightByAnchor[anchor]
            } else {
                rightByNode[unit.baseNodeID]
            }
            guard let other = match else { continue }
            let direct = unit.kind == .modified || other.kind == .modified
            record(
                .sameStatement,
                unit.kind != .added && direct ? .high : .medium,
                scope: scope,
                pair: ConflictPair(.left, ConflictEnd(unit), ConflictEnd(other)),
                baseNodeIDs: [unit.baseNodeID],
                prompt: ConflictPrompt.sameStatement(left: unit, right: other, function: name)
            )
        }
    }

    /// Definitions `branch` changes and the uses they reach that the other branch changes or adds.
    private mutating func findDataConfluence(
        _ branch: ConflictBranch,
        definitions: ConflictFunctionChanges,
        uses: ConflictFunctionChanges,
        base: ConflictBaseFunction,
        scope: ConflictScope,
        name: String
    ) {
        var changedUses: [StableID: ConflictUnit] = [:]
        for unit in uses.behavioral where unit.kind != .added {
            changedUses[unit.baseNodeID] = unit
        }
        let addedReads = Self.addedReads(uses)
        for definition in definitions.behavioral where definition.kind != .added {
            let reads = base.reaches(from: definition.baseNodeID, maxHops: max(1, options.maxDataHops))
                .compactMap { reach in
                    changedUses[reach.node].map { (use: $0, symbols: reach.symbols, hops: reach.hops) }
                } + (addedReads[definition.baseNodeID] ?? []).map { (use: $0.use, symbols: [$0.symbol], hops: 0) }
            for read in reads {
                record(
                    .dataConfluence,
                    read.hops == 1 ? .high : .medium,
                    scope: scope,
                    pair: ConflictPair(branch, ConflictEnd(definition), ConflictEnd(read.use)),
                    baseNodeIDs: [definition.baseNodeID, read.use.baseNodeID],
                    symbol: read.symbols.first,
                    prompt: ConflictPrompt.dataConfluence(
                        branch,
                        definition: definition,
                        use: read.use,
                        symbol: read.symbols.first ?? "",
                        through: Array(read.symbols.dropFirst()),
                        function: name
                    )
                )
            }
        }
    }

    /// The added nodes that read a kept definition in the branch's graph, by the definition's base node ID.
    private static func addedReads(_ changes: ConflictFunctionChanges) -> [StableID: [(
        use: ConflictUnit,
        symbol: String
    )]] {
        let added = changes.behavioral.filter { $0.kind == .added }
        guard !added.isEmpty, let edges = changes.function.dataFlow?.newGraph?.edges else { return [:] }
        let edgesByUse = Dictionary(grouping: edges, by: \.use)
        var result: [StableID: [(use: ConflictUnit, symbol: String)]] = [:]
        for unit in added {
            for node in unit.behavioralNodes {
                guard let new = node.new else { continue }
                for edge in edgesByUse[new.id] ?? [] {
                    guard let definition = changes.baseIDByNewID[edge.definition] else { continue }
                    result[definition, default: []].append((unit.focused(on: node), edge.symbol))
                }
            }
        }
        return result
    }

    /// Decisions `branch` changes and the statements depending on them that the other branch changes or adds.
    private mutating func findControlConfluence(
        _ branch: ConflictBranch,
        decisions: ConflictFunctionChanges,
        dependents: ConflictFunctionChanges,
        base: ConflictBaseFunction,
        scope: ConflictScope,
        name: String
    ) {
        let changed = decisions.behavioral.filter { $0.kind != .added && base.isDecision($0.baseNodeID) }
        guard !changed.isEmpty, let analysis = base.analysis else { return }
        let added = Self.addedControllers(dependents)
        for decision in changed {
            let id = decision.baseNodeID
            let direct = Set(analysis.controlDependence.dependents(of: id))
            let all = analysis.controlDependence.transitiveDependents(of: id)
            var pairs: [(unit: ConflictUnit, confidence: FlowConflictConfidence)] = []
            for unit in dependents.behavioral where unit.kind != .added && unit.baseNodeID != id {
                if all.contains(unit.baseNodeID) {
                    pairs.append((unit, direct.contains(unit.baseNodeID) ? .high : .medium))
                }
            }
            pairs += added.filter { $0.controllers.contains(id) }.map { ($0.unit, .medium) }
            for (unit, confidence) in pairs {
                record(
                    .controlConfluence,
                    confidence,
                    scope: scope,
                    pair: ConflictPair(branch, ConflictEnd(decision), ConflictEnd(unit)),
                    baseNodeIDs: [id, unit.baseNodeID],
                    prompt: ConflictPrompt.controlConfluence(
                        branch,
                        decision: decision,
                        dependent: unit,
                        function: name
                    )
                )
            }
        }
    }

    /// Each added node and the base decisions it depends on in the branch's graph.
    private static func addedControllers(
        _ changes: ConflictFunctionChanges
    ) -> [(unit: ConflictUnit, controllers: Set<StableID>)] {
        let added = changes.behavioral.filter { $0.kind == .added }
        guard !added.isEmpty, let graph = changes.function.newGraph else { return [] }
        let analysis = FlowGraphAnalysis(graph)
        return added.flatMap { unit in
            unit.behavioralNodes.compactMap { node -> (unit: ConflictUnit, controllers: Set<StableID>)? in
                guard let new = node.new else { return nil }
                let controllers = analysis.controlDependence.transitiveControllers(of: new.id)
                return (unit.focused(on: node), Set(controllers.compactMap { changes.baseIDByNewID[$0] }))
            }
        }
    }
}
