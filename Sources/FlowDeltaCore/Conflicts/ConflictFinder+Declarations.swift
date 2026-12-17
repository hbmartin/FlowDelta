/// A function one branch changes in a way calls can notice: its behavior, its name, its declaration or its
/// existence.
struct ConflictCallee {
    enum Change {
        case changed
        case removed
        case renamed(String)
        /// The declaration's header tokens changed, such as its parameters, and with them, when
        /// `changesBehavior`, what the function does.
        case redeclared(changesBehavior: Bool)
    }

    /// How prompts name the function: its base name, or an initializer's qualified name.
    let name: String
    /// The name calls use: the base name, or an initializer's type when it has one.
    let symbol: String
    let qualifiedName: String
    /// The base path.
    let path: String
    /// The base container path, which an initializer's calls through `self` share.
    let container: [String]
    /// For an initializer, its type, the innermost container, or nil outside any.
    let typeName: String?
    /// The initializer's own name, such as `init` or `__init__`, which calls such as `self.init(` use; nil for a
    /// function that is not an initializer.
    let initializerName: String?
    let change: Change
    let end: ConflictEnd
}

/// A call in a statement's label: a name followed by `(`, and the name before the `.`, or Rust's `::`, in front of
/// it, if any.
struct ConflictCall {
    let name: String
    let receiver: String?

    /// The calls in `label`, in order: each identifier, not part of a longer one, that the next character other
    /// than a space or tab shows is called, past a Rust turbofish such as `::<u8>`.
    static func calls(in label: String) -> [ConflictCall] {
        let characters = Array(label)
        var calls: [ConflictCall] = []
        var index = 0
        while index < characters.count {
            guard isIdentifierCharacter(characters[index]) else {
                index += 1
                continue
            }
            let start = index
            while index < characters.count, isIdentifierCharacter(characters[index]) {
                index += 1
            }
            var next = skippingTurbofish(characters, from: skippingBlanks(characters, from: index))
            next = skippingBlanks(characters, from: next)
            guard next < characters.count, characters[next] == "(" else { continue }
            var receiver: String?
            let separator = start >= 1 && characters[start - 1] == "." ? 1
                : start >= 2 && characters[start - 1] == ":" && characters[start - 2] == ":" ? 2 : 0
            if separator > 0, start > separator, isIdentifierCharacter(characters[start - separator - 1]) {
                var receiverStart = start - separator - 1
                while receiverStart > 0, isIdentifierCharacter(characters[receiverStart - 1]) {
                    receiverStart -= 1
                }
                receiver = String(characters[receiverStart ..< (start - separator)])
            }
            calls.append(ConflictCall(name: String(characters[start ..< index]), receiver: receiver))
        }
        return calls
    }

    private static func skippingBlanks(_ characters: [Character], from start: Int) -> Int {
        var index = start
        while index < characters.count, characters[index] == " " || characters[index] == "\t" {
            index += 1
        }
        return index
    }

    /// The index past a turbofish `::<…>` that starts at `start`, its angle brackets balanced, or `start` when
    /// none does.
    private static func skippingTurbofish(_ characters: [Character], from start: Int) -> Int {
        guard start + 2 < characters.count, characters[start] == ":", characters[start + 1] == ":",
              characters[start + 2] == "<"
        else { return start }
        var depth = 0
        for index in (start + 2) ..< characters.count {
            switch characters[index] {
            case "<":
                depth += 1
            case ">" where characters[index - 1] != "-":
                depth -= 1
                if depth == 0 {
                    return index + 1
                }
            default:
                break
            }
        }
        return start
    }

    static func isIdentifier(_ name: String) -> Bool {
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy(isIdentifierCharacter)
    }

    static func isIdentifierCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "$"
    }
}

/// The callees of one branch by the names calls use.
private struct ConflictCalleeIndex {
    /// A callee a name reaches, and whether the name is an initializer's own name, which only some calls reach.
    private struct Entry {
        let callee: Int
        let throughInitializerName: Bool
    }

    /// The selves a call to an initializer's own name goes through to reach an initializer of the caller's type.
    private static let selves: Set<String> = ["self", "Self", "this"]

    let callees: [ConflictCallee]
    private let entries: [String: [Entry]]

    init(_ callees: [ConflictCallee]) {
        self.callees = callees
        var entries: [String: [Entry]] = [:]
        for (index, callee) in callees.enumerated() {
            if callee.initializerName == nil || callee.typeName != nil {
                entries[callee.symbol, default: []].append(Entry(callee: index, throughInitializerName: false))
            }
            if let name = callee.initializerName, name != callee.typeName {
                entries[name, default: []].append(Entry(callee: index, throughInitializerName: true))
            }
        }
        self.entries = entries
    }

    /// The callees `label` calls from a function of `container`, as indices into `callees`, sorted. A changed
    /// initializer is called by its type's name; by its own name, as in `self.init(`, only from its own type or
    /// through its type's name, so a `super.init(` or another type's `self.init(` does not reach it.
    func callees(calledBy label: String, from container: [String]) -> [Int] {
        var matched: Set<Int> = []
        for call in ConflictCall.calls(in: label) {
            for entry in entries[call.name] ?? [] {
                let callee = callees[entry.callee]
                if entry.throughInitializerName {
                    guard let receiver = call.receiver else { continue }
                    let throughSelf = Self.selves.contains(receiver) && container == callee.container
                    guard throughSelf || receiver == callee.typeName else { continue }
                }
                matched.insert(entry.callee)
            }
        }
        return matched.sorted()
    }
}

extension ConflictFinder {
    /// Calls the other branch adds or changes to functions `branch` changes, renames, re-declares or removes.
    ///
    /// A call is a changed statement whose label names the function followed by `(`: its base name, or for an
    /// initializer its type's name (see `ConflictCalleeIndex`). The confidence is high when the calling branch's
    /// call graph resolves the call to the function, medium when the call graph only names it, and low when only
    /// the label does.
    mutating func findCallInterference(changedBy branch: ConflictBranch) {
        let index = ConflictCalleeIndex(Self.callees(side(branch)))
        guard !index.callees.isEmpty else { return }
        let callers = side(branch.other)
        for function in callers.functions {
            let changes = callers.changes(of: function)
            let container = (function.entityChange.old ?? function.entityChange.new)?.resolvedContainerPath ?? []
            let rustTargets = Self.rustTargets(of: function, in: callers)
            for node in function.nodes where node.noise == nil && (node.state == .added || node.state == .modified) {
                guard let new = node.new, !new.isStructural else { continue }
                for calleeIndex in index.callees(calledBy: new.label, from: container) {
                    let callee = index.callees[calleeIndex]
                    if let targets = rustTargets[callee.symbol], !targets.contains(where: {
                        $0.external || $0.path.map { ExactPath.isSame($0, as: callee.path) } == true
                            && $0.name == callee.qualifiedName
                    }) {
                        continue
                    }
                    recordCall(branch, callee: callee, node: node, in: function, changes: changes)
                }
            }
        }
    }

    private static func rustTargets(of caller: FunctionFlowDelta, in side: ConflictSide) -> [String: [CallGraphNode]] {
        guard SourceLanguage(path: caller.path) == .rust,
              let id = side.callNodeIdentities.node(for: caller.entityChange)
        else { return [:] }
        let targets = (side.calleesByCaller[id] ?? []).compactMap { side.callGraphNodes[$0] }
        return Dictionary(grouping: targets) { RustModules.identifier(IndexedCallMerge.simpleName($0.name)) }
    }

    private mutating func recordCall(
        _ branch: ConflictBranch,
        callee: ConflictCallee,
        node: FlowNodeDelta,
        in function: FunctionFlowDelta,
        changes: ConflictFunctionChanges
    ) {
        guard let new = node.new else { return }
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
            Self.confidence(of: callee, calledBy: function, in: side(branch.other)),
            scope: ConflictScope(function),
            pair: ConflictPair(branch, callee.end, end),
            baseNodeIDs: unit.map { [$0.baseNodeID] } ?? [],
            symbol: callee.symbol,
            prompt: ConflictPrompt.callInterference(
                branch,
                callee: callee,
                callAdded: node.state == .added,
                call: new.label,
                caller: function.conflictShortName
            )
        )
    }

    /// The functions a branch removes, renames, re-declares or changes the behavior of, in function delta order.
    private static func callees(_ side: ConflictSide) -> [ConflictCallee] {
        side.functions.compactMap { function -> ConflictCallee? in
            guard let old = function.entityChange.old else { return nil }
            let new = function.entityChange.new
            let change: ConflictCallee.Change
            if let new, new.name != old.name {
                change = .renamed(new.name)
            } else if new == nil {
                change = .removed
            } else if ConflictDeclaration.headerChange(function.entityChange) != nil {
                change = .redeclared(changesBehavior: function.changesBehavior)
            } else if function.changesBehavior {
                change = .changed
            } else {
                return nil
            }
            let isInitializer = old.kind == .initializer || isConstructorByName(old)
            let type = isInitializer ? old.resolvedContainerPath.last.flatMap { name in
                ConflictCall.isIdentifier(name) ? name : nil
            } : nil
            let ownName = ConflictCall.isIdentifier(old.name) ? old.name : nil
            guard let symbol = type ?? ownName else { return nil }
            let entity = new ?? old
            return ConflictCallee(
                name: isInitializer ? old.qualifiedName : old.name,
                symbol: symbol,
                qualifiedName: old.qualifiedName,
                path: old.path,
                container: old.resolvedContainerPath,
                typeName: type,
                initializerName: isInitializer ? ownName : nil,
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

    /// Whether `entity` is a constructor by the name its language gives constructors, such as Python's `__init__`,
    /// for extractors that report it as a method. Only a declaration inside a type can be one: a top-level
    /// `def init():` is an ordinary function.
    private static func isConstructorByName(_ entity: SourceEntity) -> Bool {
        guard !entity.resolvedContainerPath.isEmpty, let language = SourceLanguage(path: entity.path) else {
            return false
        }
        let name: String? = switch language {
        case .swift: "init"
        case .python: "__init__"
        case .typescript, .javascript: "constructor"
        case .go, .rust: nil
        }
        return entity.name == name
    }

    private static func confidence(
        of callee: ConflictCallee,
        calledBy caller: FunctionFlowDelta,
        in side: ConflictSide
    ) -> FlowConflictConfidence {
        var confidence = FlowConflictConfidence.low
        let node = side.callNodeIdentities.node(for: caller.entityChange)
        for id in node.flatMap({ side.calleesByCaller[$0] }) ?? [] {
            guard let node = side.callGraphNodes[id] else { continue }
            if !node.external, node.name == callee.qualifiedName,
               node.path.map({ ExactPath.isSame($0, as: callee.path) }) == true
            {
                return .high
            }
            if node.external, node.name == callee.symbol {
                confidence = .medium
            }
        }
        return confidence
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
                    key: "added-entity:\(key.text)",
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
    private static func additions(_ side: ConflictSide) -> [AdditionKey: SourceEntity] {
        var result: [AdditionKey: SourceEntity] = [:]
        for change in side.report.entityChanges where change.kind == .added {
            guard let entity = change.new else { continue }
            let key = AdditionKey(entity)
            if let current = result[key], current.id <= entity.id {
                continue
            }
            result[key] = entity
        }
        return result
    }
}

/// Where a branch adds a declaration: its file, by the bytes of its path, its qualified name and its container. Two
/// files whose paths differ only in how an accent is composed are two places. Keys sort by path, as `ExactPath` does,
/// then by name and container.
private struct AdditionKey: Hashable, Comparable {
    let path: ExactPath
    let qualifiedName: String
    let container: String

    init(_ entity: SourceEntity) {
        path = ExactPath(entity.path)
        qualifiedName = entity.qualifiedName
        container = entity.resolvedContainerPath.joined(separator: "\u{1}")
    }

    /// The key as one string, which a finding's ends name.
    var text: String {
        [path.path, qualifiedName, container].joined(separator: "\u{0}")
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.path, lhs.qualifiedName, lhs.container) < (rhs.path, rhs.qualifiedName, rhs.container)
    }
}
