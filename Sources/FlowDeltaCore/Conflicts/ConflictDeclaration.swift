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
    /// The declaration's header lines in `baseText`, the base text of its file: from its first line to the line its
    /// body starts on when header text comes before the body there, as in `) {`, `): Promise<User> => api.get(id)`
    /// or a Python `): return total`, and else to the line before, as for a Python block or a brace on a line of its
    /// own. Without the text, the header runs to the body's line.
    func conflictHeaderLines(baseText: String?) -> ClosedRange<Int> {
        let start = range.start.line
        let bodyStart = body.range.start
        guard bodyStart.line > start else { return start ... start }
        let sharesLine = baseText.map { Self.hasText(before: bodyStart, in: $0) } ?? true
        return start ... (sharesLine ? bodyStart.line : bodyStart.line - 1)
    }

    /// Whether `text` has anything but whitespace on the line of `location` before it.
    private static func hasText(before location: SourceLocation, in text: String) -> Bool {
        let lines = text.split(separator: "\n", maxSplits: location.line + 1, omittingEmptySubsequences: false)
        guard location.line < lines.count else { return true }
        let prefix = lines[location.line].utf16.prefix(location.utf16Column)
        return String(decoding: prefix, as: UTF16.self).contains { !$0.isWhitespace }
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
