extension FlowExplainer {
    /// The function delta, and node delta for a node, that `query` names.
    func resolve(_ query: FlowExplainQuery) throws -> FlowExplainTarget {
        let target: FlowExplainTarget? = switch query {
        case let .node(id): try single(nodeMatches(id), for: query)
        case let .function(name): try single(functionMatches(name), for: query)
        case let .location(path, line, side): locate(path: path, line: line, side: side)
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
        throw FlowExplainError.ambiguous(query, candidates: matches.map(Self.candidate).sorted { lhs, rhs in
            (lhs.path, lhs.line ?? Int.max, lhs.functionName, lhs.functionID)
                < (rhs.path, rhs.line ?? Int.max, rhs.functionName, rhs.functionID)
        })
    }

    /// The match as a candidate, placed in the target, or in the base when only the base has the node or function.
    private static func candidate(_ match: FlowExplainTarget) -> FlowExplainCandidate {
        let function = match.function
        let change = function.entityChange
        let node = match.nodeID.flatMap { id in function.nodes.first { $0.id == id } }
        let onTarget = node.map { $0.new != nil } ?? (change.new != nil)
        let entity = onTarget ? change.new ?? change.old : change.old ?? change.new
        let line = node.map { FlowExplainContext.startLine(of: onTarget ? $0.new : $0.old) }
            ?? entity?.range.start.line
        let path = entity.map(\.path).flatMap { $0.isEmpty ? nil : $0 } ?? match.file.path
        return FlowExplainCandidate(
            functionID: function.id,
            functionName: function.displayName,
            path: path,
            nodeID: node?.id,
            label: node.map(FlowExplainContext.label),
            line: line,
            side: onTarget ? .target : .base
        )
    }

    // MARK: Locations

    /// What covers the 1-based `line` of `path` on `side`. Without a side, the target is read, and the base only
    /// when no target callable covers the line.
    private func locate(path: String, line: Int, side: FlowExplainSide?) -> FlowExplainTarget? {
        guard line > 0 else { return nil }
        var relative = Substring(path)
        while relative.hasPrefix("./") {
            relative = relative.dropFirst(2)
        }
        let path = String(relative)
        let index = line - 1
        if let side {
            return locate(path, line: index, on: side)
        }
        if let target = locate(path, line: index, on: .target) {
            return target
        }
        return callableCovers(path, line: index) ? nil : locate(path, line: index, on: .base)
    }

    /// Whether a target callable declared in `path`, changed or not, covers the 0-based `line`. Types, extensions
    /// and top-level bindings do not count: their declarations span the members a revision may have removed.
    private func callableCovers(_ path: String, line: Int) -> Bool {
        report.files.contains { file in
            file.entityChanges.contains { change in
                guard let entity = change.new, Self.isCallable(entity.kind) else { return false }
                return Self.path(of: entity, in: file, on: .target) == path
                    && FlowExplainLines.lines(of: entity.range).contains(line)
            }
        }
    }

    private static func isCallable(_ kind: EntityKind) -> Bool {
        switch kind {
        case .function, .method, .initializer, .deinitializer, .subscriptDeclaration, .operatorDeclaration: true
        case .type, .typeExtension, .topLevelBinding: false
        }
    }

    /// The file `entity` is declared in on `side`: its own path, or its file's path on that side in reports that
    /// leave the entity's empty. A function the report files under its target file may be declared elsewhere in
    /// the base, as a moved function is.
    private static func path(of entity: SourceEntity, in file: FileFlowDelta, on side: FlowExplainSide) -> String? {
        guard entity.path.isEmpty else { return entity.path }
        return side == .target ? file.comparison.new?.path : file.comparison.old?.path
    }

    /// On `side`, the innermost function delta whose declaration in `path` covers the 0-based `line`, with the node
    /// in it the line belongs to, if any.
    private func locate(_ path: String, line: Int, on side: FlowExplainSide) -> FlowExplainTarget? {
        var best: (key: FunctionCover, file: FileFlowDelta, function: FunctionFlowDelta)?
        for file in report.files {
            for function in file.functionDeltas {
                let entity = side == .target ? function.entityChange.new : function.entityChange.old
                guard let entity, Self.path(of: entity, in: file, on: side) == path,
                      FlowExplainLines.lines(of: entity.range).contains(line) else { continue }
                let key = FunctionCover(range: entity.range, id: function.id)
                if best.map({ key < $0.key }) ?? true {
                    best = (key, file, function)
                }
            }
        }
        guard let best else { return nil }
        let node = NodeCover.node(of: best.function, on: side, line: line)
        return FlowExplainTarget(file: best.file, function: best.function, nodeID: node, side: side)
    }
}

/// Orders the function declarations covering a line innermost first. Declarations nest or are apart, so the
/// shortest is the innermost; ties go to the later start, then the ID.
private struct FunctionCover: Comparable {
    let length: Int
    let start: Int
    let id: StableID

    init(range: SourceRange, id: StableID) {
        length = range.end.utf16Offset - range.start.utf16Offset
        start = range.start.utf16Offset
        self.id = id
    }

    static func < (lhs: FunctionCover, rhs: FunctionCover) -> Bool {
        (lhs.length, -lhs.start, lhs.id) < (rhs.length, -rhs.start, rhs.id)
    }
}

/// A node covering a line, with what decides between it and the other nodes on the line.
private struct NodeCover {
    let id: StableID
    /// The node's shortest source range that covers the line.
    let start: Int
    let end: Int
    /// 0 for an added, removed or modified node, 1 for an affected one and 2 for a retained one.
    let change: Int
    /// 0 for a statement, 1 for a decision's header and 2 for a structural node.
    let role: Int

    /// The node of `function` on `side` that the 0-based `line` belongs to: the innermost of the nodes covering it,
    /// and among nodes beside one another, a changed node, then a statement rather than a decision's header, then
    /// the first in source order. Nil when no node covers the line, as on a closing brace.
    static func node(of function: FunctionFlowDelta, on side: FlowExplainSide, line: Int) -> StableID? {
        let covers = function.nodes.compactMap { node -> NodeCover? in
            guard let flow = side == .target ? node.new : node.old else { return nil }
            let ranges = flow.sourceRanges.filter { FlowExplainLines.lines(of: $0).contains(line) }
            guard let range = ranges.min(by: { length(of: $0) < length(of: $1) }) else { return nil }
            return NodeCover(node: node, flow: flow, range: range)
        }
        let innermost = covers.filter { outer in !covers.contains { outer.strictlyContains($0) } }
        return innermost.min { lhs, rhs in
            (lhs.change, lhs.role, lhs.start, lhs.id) < (rhs.change, rhs.role, rhs.start, rhs.id)
        }?.id
    }

    private init(node: FlowNodeDelta, flow: FlowNode, range: SourceRange) {
        id = node.id
        start = range.start.utf16Offset
        end = range.end.utf16Offset
        change = switch node.state {
        case .added, .removed, .modified: 0
        case .affected: 1
        case .retained: 2
        }
        role = flow.isStructural ? 2 : Self.role(of: flow.kind)
    }

    private static func role(of kind: FlowNodeKind) -> Int {
        switch kind {
        case .basicBlock, .deferBlock: 0
        case .condition, .switchCase, .catchBlock: 1
        case .entry, .exit, .errorExit: 2
        }
    }

    private static func length(of range: SourceRange) -> Int {
        range.end.utf16Offset - range.start.utf16Offset
    }

    /// Whether this node's range holds `other`'s and is longer, as a statement holds the statements nested in it.
    private func strictlyContains(_ other: NodeCover) -> Bool {
        start <= other.start && other.end <= end && (start, end) != (other.start, other.end)
    }
}
