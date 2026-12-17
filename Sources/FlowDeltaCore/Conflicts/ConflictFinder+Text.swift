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
    /// Whether the item is the whole range of a type or extension the branch removes.
    var isTypeRemoval = false
}

extension ConflictFinder {
    /// Base lines both branches change, from the ranges of changed statements and declarations. Noise counts here,
    /// since even a formatting edit changes text. Insertions have low confidence and other overlaps medium.
    mutating func findTextualOverlap() {
        let leftItems = Self.textItems(left)
        let rightItems = Self.textItems(right)
        for file in leftItems.keys.sorted() {
            guard let lefts = leftItems[file], let rights = rightItems[file] else { continue }
            let path = file.path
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

    /// Whether a finding about a removed function already pairs the items: both are in that function, or one is a
    /// removed type, whose range spans the function.
    private func isCovered(_ leftItem: ConflictTextItem, _ rightItem: ConflictTextItem) -> Bool {
        if let id = leftItem.functionID, id == rightItem.functionID, coveredFunctions.contains(id) {
            return true
        }
        for (type, member) in [(leftItem, rightItem), (rightItem, leftItem)] where type.isTypeRemoval {
            if let id = member.functionID, coveredFunctions.contains(id) {
                return true
            }
        }
        return false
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

    /// A branch's changed base lines by the bytes of their base path, each path's items sorted by first line, then
    /// key: the changed statements of functions, the headers of declarations it renames or whose header tokens it
    /// changes, and the whole range of other declaration changes that count as text (see `isTextual`). Two files whose
    /// paths differ only in how an accent is composed keep their lines apart.
    private static func textItems(_ side: ConflictSide) -> [ExactPath: [ConflictTextItem]] {
        var items: [ExactPath: [ConflictTextItem]] = [:]
        var functionEntities: Set<StableID> = []
        for function in side.functions {
            guard let old = function.entityChange.old else { continue }
            functionEntities.insert(old.id)
            for unit in side.changes(of: function).units {
                guard let lines = unit.lines else { continue }
                items[ExactPath(old.path), default: []].append(ConflictTextItem(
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
            guard let header = ConflictDeclaration.headerChange(function.entityChange) else { continue }
            items[ExactPath(old.path), default: []].append(ConflictTextItem(
                key: header.key,
                lines: old.declarationHeaderLines(in: side.baseTexts[ExactPath(old.path)]),
                isInsertion: false,
                functionID: old.id,
                functionName: function.conflictShortName,
                qualifiedName: old.qualifiedName,
                baseNodeID: nil,
                location: header.location
            ))
        }
        for change in side.report.entityChanges where change.kind != .unchanged {
            guard let old = change.old, !functionEntities.contains(old.id),
                  let lines = lines(of: change, baseText: side.baseTexts[ExactPath(old.path)])
            else {
                continue
            }
            let entity = change.new ?? old
            items[ExactPath(old.path), default: []].append(ConflictTextItem(
                key: ConflictDeclaration.key(old),
                lines: lines,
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
                ),
                isTypeRemoval: change.new == nil && (old.kind == .type || old.kind == .typeExtension)
            ))
        }
        return items.mapValues { pathItems in
            pathItems.sorted { ($0.lines.lowerBound, $0.key) < ($1.lines.lowerBound, $1.key) }
        }
    }

    /// The base lines a declaration change outside function deltas touches: its whole range when it counts as text,
    /// else its header when the branch renames it or changes its header tokens.
    private static func lines(of change: EntityChange, baseText: String?) -> ClosedRange<Int>? {
        guard let old = change.old else { return nil }
        if isTextual(change) {
            return old.range.start.line ... max(old.range.start.line, old.range.end.line)
        }
        return ConflictDeclaration.headerChange(change) == nil ? nil : old.declarationHeaderLines(in: baseText)
    }

    /// Whether a declaration change outside function deltas counts its whole base range: a top-level binding or a
    /// callable without a flow graph, or a removed type. A type that stays is left to its members, since its range
    /// spans them all, apart from its header.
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
