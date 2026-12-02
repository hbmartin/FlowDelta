extension FlowExplainer {
    /// The function delta, and node delta for a node, that `query` names.
    func resolve(_ query: FlowExplainQuery) throws -> FlowExplainTarget {
        let target: FlowExplainTarget? = switch query {
        case let .node(id): try single(nodeMatches(id), for: query)
        case let .function(name): try single(functionMatches(name), for: query)
        case let .location(path, line): locate(path: path, line: line)
        }
        guard let target else { throw FlowExplainError.notFound(query) }
        return target
    }

    /// The node deltas with ID `id`, or failing that, those whose old or new node has it; at most one per function.
    private func nodeMatches(_ id: StableID) -> [FlowExplainTarget] {
        var exact: [FlowExplainTarget] = []
        var sides: [FlowExplainTarget] = []
        for file in report.files {
            for function in file.functionDeltas {
                if let node = function.nodes.first(where: { $0.id == id }) {
                    exact.append(FlowExplainTarget(file: file, function: function, nodeID: node.id))
                } else if let node = function.nodes.first(where: { $0.old?.id == id || $0.new?.id == id }) {
                    sides.append(FlowExplainTarget(file: file, function: function, nodeID: node.id))
                }
            }
        }
        return exact.isEmpty ? sides : exact
    }

    /// The function deltas whose qualified name is `name`, or failing that, those `name` names in a shorter form.
    private func functionMatches(_ name: String) -> [FlowExplainTarget] {
        guard !name.isEmpty else { return [] }
        var exact: [FlowExplainTarget] = []
        var shorter: [FlowExplainTarget] = []
        for file in report.files {
            for function in file.functionDeltas {
                let entities = [function.entityChange.new, function.entityChange.old].compactMap(\.self)
                let target = FlowExplainTarget(file: file, function: function, nodeID: nil)
                if entities.contains(where: { $0.qualifiedName == name }) {
                    exact.append(target)
                } else if entities.contains(where: { Self.isShortName(name, of: $0) }) {
                    shorter.append(target)
                }
            }
        }
        return exact.isEmpty ? shorter : exact
    }

    /// Whether `name` is the entity's qualified name without its parameter clause, a dot-separated trailing part of
    /// either, or its own name.
    private static func isShortName(_ name: String, of entity: SourceEntity) -> Bool {
        let qualified = entity.qualifiedName
        let bare = qualified.firstIndex(of: "(").map { String(qualified[..<$0]) } ?? qualified
        return name == bare || name == entity.name || qualified.hasSuffix("." + name) || bare.hasSuffix("." + name)
    }

    /// The only match, or nil without one; several are ambiguous.
    private func single(_ matches: [FlowExplainTarget], for query: FlowExplainQuery) throws -> FlowExplainTarget? {
        guard matches.count > 1 else { return matches.first }
        let candidates = matches.map { match -> FlowExplainCandidate in
            let function = match.function
            let node = match.nodeID.flatMap { id in function.nodes.first { $0.id == id } }
            let entity = function.entityChange.new ?? function.entityChange.old
            let line = node.map { FlowExplainContext.startLine(of: $0.new) ?? FlowExplainContext.startLine(of: $0.old) }
                ?? entity?.range.start.line
            return FlowExplainCandidate(
                functionID: function.id,
                functionName: function.displayName,
                path: function.path.isEmpty ? match.file.path : function.path,
                nodeID: node?.id,
                label: node.map(FlowExplainContext.label),
                line: line
            )
        }
        throw FlowExplainError.ambiguous(query, candidates: candidates.sorted { lhs, rhs in
            (lhs.path, lhs.line ?? Int.max, lhs.functionName, lhs.functionID)
                < (rhs.path, rhs.line ?? Int.max, rhs.functionName, rhs.functionID)
        })
    }

    // MARK: Locations

    /// What covers the 1-based `line` of `path`: in the target, then in the base when no target declaration covers
    /// the line.
    private func locate(path: String, line: Int) -> FlowExplainTarget? {
        guard line > 0 else { return nil }
        var relative = Substring(path)
        while relative.hasPrefix("./") {
            relative = relative.dropFirst(2)
        }
        let path = String(relative)
        let index = line - 1
        if let target = locate(path, line: index, side: .target) {
            return target
        }
        let declared = report.files.contains { file in
            file.comparison.new?.path == path && file.entityChanges.contains { change in
                change.new.map { FlowExplainLines.lines(of: $0.range).contains(index) } == true
            }
        }
        return declared ? nil : locate(path, line: index, side: .base)
    }

    private enum Side {
        case base
        case target
    }

    /// The innermost node on one side that covers the 0-based `line`, or failing that, the innermost function.
    /// A base search also reads a renamed file under its target path.
    private func locate(_ path: String, line: Int, side: Side) -> FlowExplainTarget? {
        var bestNode: (key: CoverKey, target: FlowExplainTarget)?
        var bestFunction: (key: CoverKey, target: FlowExplainTarget)?
        for file in report.files {
            guard file.comparison.new?.path == path || side == .base && file.comparison.old?.path == path else {
                continue
            }
            for function in file.functionDeltas {
                let entity = side == .target ? function.entityChange.new : function.entityChange.old
                guard let entity else { continue }
                if let key = CoverKey(entity.range, line: line, id: function.id), key < bestFunction?.key {
                    bestFunction = (key, FlowExplainTarget(file: file, function: function, nodeID: nil))
                }
                for node in function.nodes {
                    guard let flow = side == .target ? node.new : node.old else { continue }
                    for range in flow.sourceRanges {
                        guard let key = CoverKey(range, line: line, id: node.id, structural: flow.isStructural),
                              key < bestNode?.key else { continue }
                        bestNode = (key, FlowExplainTarget(file: file, function: function, nodeID: node.id))
                    }
                }
            }
        }
        return bestNode?.target ?? bestFunction?.target
    }
}

/// Orders the ranges that cover a line innermost first: shortest, then starting last, then statements before
/// structural nodes, then by ID.
private struct CoverKey: Comparable {
    let length: Int
    let start: Int
    let structural: Bool
    let id: StableID

    /// Nil when `range` does not cover the 0-based `line`.
    init?(_ range: SourceRange, line: Int, id: StableID, structural: Bool = false) {
        guard FlowExplainLines.lines(of: range).contains(line) else { return nil }
        length = range.end.utf16Offset - range.start.utf16Offset
        start = range.start.utf16Offset
        self.structural = structural
        self.id = id
    }

    static func < (lhs: CoverKey, rhs: CoverKey) -> Bool {
        if lhs.length != rhs.length {
            return lhs.length < rhs.length
        }
        if lhs.start != rhs.start {
            return lhs.start > rhs.start
        }
        if lhs.structural != rhs.structural {
            return !lhs.structural
        }
        return lhs.id < rhs.id
    }

    /// Whether `lhs` is inner to `rhs`, or `rhs` is nil.
    static func < (lhs: CoverKey, rhs: CoverKey?) -> Bool {
        rhs.map { lhs < $0 } ?? true
    }
}
