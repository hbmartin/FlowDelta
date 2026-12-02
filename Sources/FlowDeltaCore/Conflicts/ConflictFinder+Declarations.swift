/// A function one branch changes in a way calls can notice: its behavior, its name, or its existence.
struct ConflictCallee {
    enum Change {
        case changed
        case removed
        case renamed(String)
    }

    /// The base name calls use.
    let name: String
    let qualifiedName: String
    /// The base path.
    let path: String
    let change: Change
    let end: ConflictEnd
}

extension ConflictFinder {
    /// Calls the other branch adds or changes to functions `branch` changes, renames or removes.
    ///
    /// A call is a changed statement whose label names the function's base name followed by `(`. The confidence is
    /// high when the calling branch's call graph resolves the call to the function, medium when the call graph only
    /// names it, and low when only the label does.
    mutating func findCallInterference(changedBy branch: ConflictBranch) {
        let callees = Self.callees(side(branch))
        guard !callees.isEmpty else { return }
        let callers = side(branch.other)
        for function in callers.functions {
            let changes = callers.changes(of: function)
            for node in function.nodes where node.noise == nil && (node.state == .added || node.state == .modified) {
                guard let new = node.new, !new.isStructural else { continue }
                for callee in callees where Self.label(new.label, calls: callee.name) {
                    let unit = changes.unit(containing: node.id)?.focused(on: node)
                    let end = unit.map(ConflictEnd.init) ?? ConflictEnd(
                        key: "\(function.id.rawValue)/\(node.id.rawValue)",
                        location: FlowConflictLocation(
                            path: function.path,
                            range: ConflictFunctionChanges.span(new.sourceRanges),
                            label: new.label,
                            state: node.state
                        )
                    )
                    record(
                        .callInterference,
                        Self.confidence(of: callee, calledBy: function, in: callers),
                        scope: ConflictScope(function),
                        pair: ConflictPair(branch, callee.end, end),
                        baseNodeIDs: unit.map { [$0.baseNodeID] } ?? [],
                        symbol: callee.name,
                        prompt: ConflictPrompt.callInterference(
                            branch,
                            callee: callee,
                            callAdded: node.state == .added,
                            call: new.label,
                            caller: function.conflictShortName
                        )
                    )
                }
            }
        }
    }

    /// The functions a branch removes, renames or changes the behavior of, in function delta order.
    private static func callees(_ side: ConflictSide) -> [ConflictCallee] {
        side.functions.compactMap { function -> ConflictCallee? in
            guard let old = function.entityChange.old, isIdentifier(old.name) else { return nil }
            let new = function.entityChange.new
            let change: ConflictCallee.Change
            if let new, new.name != old.name {
                change = .renamed(new.name)
            } else if new == nil {
                change = .removed
            } else if function.changesBehavior {
                change = .changed
            } else {
                return nil
            }
            let entity = new ?? old
            return ConflictCallee(
                name: old.name,
                qualifiedName: old.qualifiedName,
                path: old.path,
                change: change,
                end: ConflictEnd(
                    key: "function:\(old.id.rawValue)",
                    location: FlowConflictLocation(
                        path: entity.path,
                        range: entity.range,
                        label: entity.qualifiedName,
                        state: new == nil ? .removed : .modified
                    )
                )
            )
        }
    }

    private static func confidence(
        of callee: ConflictCallee,
        calledBy caller: FunctionFlowDelta,
        in side: ConflictSide
    ) -> FlowConflictConfidence {
        var confidence = FlowConflictConfidence.low
        for id in side.calleesByCaller[CallGraphNode.stableID(for: caller.entityChange)] ?? [] {
            guard let node = side.callGraphNodes[id] else { continue }
            if !node.external, node.name == callee.qualifiedName, node.path == callee.path {
                return .high
            }
            if node.external, node.name == callee.name {
                confidence = .medium
            }
        }
        return confidence
    }

    /// Whether `label` calls `name`: the name, not inside a longer identifier, followed by `(`.
    static func label(_ label: String, calls name: String) -> Bool {
        for range in label.ranges(of: name) {
            let before = label[..<range.lowerBound].last
            let after = label[range.upperBound...].first { $0 != " " && $0 != "\t" }
            if after == "(", before.map(isIdentifierCharacter) != true {
                return true
            }
        }
        return false
    }

    private static func isIdentifier(_ name: String) -> Bool {
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy(isIdentifierCharacter)
    }

    private static func isIdentifierCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "$"
    }

    // MARK: Both add

    /// Declarations both branches add with the same qualified name in the same file and container.
    mutating func findBothAdd() {
        let leftAdditions = Self.additions(left)
        let rightAdditions = Self.additions(right)
        for key in leftAdditions.keys.sorted() {
            guard let leftEntity = leftAdditions[key], let rightEntity = rightAdditions[key] else { continue }
            func end(_ entity: SourceEntity) -> ConflictEnd {
                ConflictEnd(
                    key: "added-entity:\(key)",
                    location: FlowConflictLocation(
                        path: entity.path,
                        range: entity.range,
                        label: entity.qualifiedName,
                        state: .added
                    )
                )
            }
            record(
                .bothAdd,
                .high,
                scope: ConflictScope(path: leftEntity.path, functionName: leftEntity.qualifiedName),
                pair: ConflictPair(.left, end(leftEntity), end(rightEntity)),
                baseNodeIDs: [],
                prompt: ConflictPrompt.bothAdd(qualifiedName: leftEntity.qualifiedName, path: leftEntity.path)
            )
        }
    }

    /// A branch's added declarations by path, qualified name and container; the smallest ID wins a repeated key.
    private static func additions(_ side: ConflictSide) -> [String: SourceEntity] {
        var result: [String: SourceEntity] = [:]
        for change in side.report.entityChanges where change.kind == .added {
            guard let entity = change.new else { continue }
            let key = [entity.path, entity.qualifiedName, entity.resolvedContainerPath.joined(separator: "\u{1}")]
                .joined(separator: "\u{0}")
            if let current = result[key], current.id <= entity.id {
                continue
            }
            result[key] = entity
        }
        return result
    }
}
