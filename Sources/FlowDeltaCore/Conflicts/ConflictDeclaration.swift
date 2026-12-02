/// Changes to a declaration as a whole rather than to its statements: its name and its header tokens.
enum ConflictDeclaration {
    /// The key of a change to the declaration as a whole, the same on both branches, so that findings about it pair.
    static func key(_ old: SourceEntity) -> String {
        "declaration:\(old.id.rawValue)"
    }

    /// The end of a change that renames the declaration or changes its header tokens, such as its parameters, or
    /// nil when the change does neither.
    static func headerChange(_ change: EntityChange) -> ConflictEnd? {
        guard let old = change.old, let new = change.new,
              old.name != new.name || !old.hasSameDeclarationHeader(as: new)
        else { return nil }
        return ConflictEnd(
            key: key(old),
            location: FlowConflictLocation(path: new.path, range: new.range, label: new.qualifiedName, state: .modified)
        )
    }

    /// The scope of a finding about the declaration: its function when it is callable, else its file.
    static func scope(_ old: SourceEntity) -> ConflictScope {
        switch old.kind {
        case .function, .method, .initializer, .deinitializer, .subscriptDeclaration, .operatorDeclaration:
            ConflictScope(path: old.path, functionName: old.qualifiedName, functionID: old.id)
        case .type, .typeExtension, .topLevelBinding:
            ConflictScope(path: old.path)
        }
    }
}

extension SourceEntity {
    /// The declaration's header lines: from its first line to the last line before its body, or to the line a
    /// braced body opens on, as in a signature ending `) {`. A body such as a Python block starts at its first
    /// statement, which is not part of the header.
    var conflictHeaderLines: ClosedRange<Int> {
        let start = range.start.line
        let bodyLine = body.range.start.line
        guard bodyLine > start else { return start ... start }
        return start ... (body.text.first { !$0.isWhitespace } == "{" ? bodyLine : bodyLine - 1)
    }
}

extension ConflictFinder {
    /// Declarations both branches rename. The finding pairs the same changes as the overlap of their headers, so it
    /// replaces it.
    mutating func findRenames() {
        let leftRenames = Self.renames(left)
        let rightRenames = Self.renames(right)
        for id in leftRenames.keys.sorted() {
            guard let leftChange = leftRenames[id], let rightChange = rightRenames[id],
                  let old = leftChange.old, let leftNew = leftChange.new, let rightNew = rightChange.new,
                  let leftEnd = ConflictDeclaration.headerChange(leftChange),
                  let rightEnd = ConflictDeclaration.headerChange(rightChange)
            else { continue }
            record(
                .sameStatement,
                leftNew.name == rightNew.name ? .medium : .high,
                scope: ConflictDeclaration.scope(old),
                pair: ConflictPair(.left, leftEnd, rightEnd),
                baseNodeIDs: [],
                prompt: ConflictPrompt.bothRename(old.name, left: leftNew.name, right: rightNew.name)
            )
        }
    }

    /// A branch's renamed declarations by base entity ID; the smallest new ID wins a repeated base ID.
    private static func renames(_ side: ConflictSide) -> [StableID: EntityChange] {
        var result: [StableID: EntityChange] = [:]
        for change in side.report.entityChanges {
            guard let old = change.old, let new = change.new, old.name != new.name else { continue }
            if let current = result[old.id]?.new, current.id <= new.id {
                continue
            }
            result[old.id] = change
        }
        return result
    }
}
