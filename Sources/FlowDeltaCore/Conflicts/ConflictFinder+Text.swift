/// Base lines one branch changes, from a change unit or a declaration outside function deltas.
struct ConflictTextItem {
    let key: String
    /// Zero-based base lines.
    let lines: ClosedRange<Int>
    /// Whether the item is added code, which only touches the lines around it.
    let isInsertion: Bool
    /// The base function's entity ID, short name and qualified name, or nil outside function deltas.
    let functionID: StableID?
    let functionName: String?
    let qualifiedName: String?
    let baseNodeID: StableID?
    let location: FlowConflictLocation
}

extension ConflictFinder {
    /// Base lines both branches change, from the ranges of changed statements and declarations. Noise counts here,
    /// since even a formatting edit changes text. Insertions have low confidence and other overlaps medium.
    mutating func findTextualOverlap() {
        let leftItems = Self.textItems(left)
        let rightItems = Self.textItems(right)
        for path in leftItems.keys.sorted() {
            guard let lefts = leftItems[path], let rights = rightItems[path] else { continue }
            for leftItem in lefts {
                for rightItem in rights {
                    if rightItem.lines.lowerBound > leftItem.lines.upperBound {
                        break
                    }
                    guard rightItem.lines.upperBound >= leftItem.lines.lowerBound,
                          !isCovered(leftItem, rightItem)
                    else { continue }
                    recordOverlap(leftItem, rightItem, path: path)
                }
            }
        }
    }

    private func isCovered(_ leftItem: ConflictTextItem, _ rightItem: ConflictTextItem) -> Bool {
        guard let id = leftItem.functionID, id == rightItem.functionID else { return false }
        return coveredFunctions.contains(id)
    }

    private mutating func recordOverlap(_ leftItem: ConflictTextItem, _ rightItem: ConflictTextItem, path: String) {
        let lines = max(leftItem.lines.lowerBound, rightItem.lines.lowerBound)
            ... min(leftItem.lines.upperBound, rightItem.lines.upperBound)
        let function = leftItem.functionID != nil ? leftItem : rightItem
        record(
            .textualOverlap,
            leftItem.isInsertion || rightItem.isInsertion ? .low : .medium,
            scope: ConflictScope(path: path, functionName: function.qualifiedName, functionID: function.functionID),
            pair: ConflictPair(
                .left,
                ConflictEnd(key: leftItem.key, location: leftItem.location),
                ConflictEnd(key: rightItem.key, location: rightItem.location)
            ),
            baseNodeIDs: [leftItem.baseNodeID, rightItem.baseNodeID].compactMap(\.self),
            prompt: ConflictPrompt.textualOverlap(lines: lines, path: path, function: function.functionName)
        )
    }

    /// A branch's changed base lines by base path, each path's items sorted by first line, then key.
    private static func textItems(_ side: ConflictSide) -> [String: [ConflictTextItem]] {
        var items: [String: [ConflictTextItem]] = [:]
        var functionEntities: Set<StableID> = []
        for function in side.functions {
            guard let old = function.entityChange.old else { continue }
            functionEntities.insert(old.id)
            for unit in side.changes(of: function).units {
                guard let lines = unit.lines else { continue }
                items[old.path, default: []].append(ConflictTextItem(
                    key: unit.key,
                    lines: lines,
                    isInsertion: unit.isInsertion,
                    functionID: old.id,
                    functionName: function.conflictShortName,
                    qualifiedName: old.qualifiedName,
                    baseNodeID: unit.baseNodeID,
                    location: unit.location
                ))
            }
        }
        for change in side.report.entityChanges where change.kind != .unchanged {
            guard let old = change.old, !functionEntities.contains(old.id), isTextual(change) else { continue }
            let entity = change.new ?? old
            items[old.path, default: []].append(ConflictTextItem(
                key: "entity:\(old.id.rawValue)",
                lines: old.range.start.line ... max(old.range.start.line, old.range.end.line),
                isInsertion: false,
                functionID: nil,
                functionName: nil,
                qualifiedName: nil,
                baseNodeID: nil,
                location: FlowConflictLocation(
                    path: entity.path,
                    range: entity.range,
                    label: entity.qualifiedName,
                    state: change.new == nil ? .removed : .modified
                )
            ))
        }
        return items.mapValues { pathItems in
            pathItems.sorted { ($0.lines.lowerBound, $0.key) < ($1.lines.lowerBound, $1.key) }
        }
    }

    /// Whether a declaration change outside function deltas counts its whole base range: a top-level binding or a
    /// callable without a flow graph, or a removed type. A type that stays is left to its members, since its range
    /// spans them all.
    private static func isTextual(_ change: EntityChange) -> Bool {
        guard let kind = change.old?.kind else { return false }
        switch kind {
        case .type, .typeExtension:
            return change.new == nil
        case .function, .method, .initializer, .deinitializer, .subscriptDeclaration, .operatorDeclaration,
             .topLevelBinding:
            return true
        }
    }
}
