import FlowDeltaCore
import FlowDeltaParse
import Foundation

/// A consistent renaming of the locals a function body declares, from their old names to their new ones.
///
/// The map is inferred from the GumTree mapping of declaration identifiers: an old local `a` renames to `b` when
/// every declaration of `a` maps to a declaration of `b` and every declaration of `b` comes from one of `a`, so
/// the map is a bijection on the body's locals. A name is left out (compared as written) when
/// - it is a parameter, or a name a body does not declare, such as a capture or a global;
/// - the new name is already in use in the old body, or the old name is still in use in the new body, anywhere but
///   after a dot (so the new name cannot shadow or be shadowed by another binding);
/// - some use of either name is outside the reach of its declarations, as when it names a property or a global; or
/// - it is declared `global` or `nonlocal`.
struct LocalRenameMap: Hashable, Sendable {
    /// Old name to new name, for the locals whose names changed, each as its `RewriteGrammar.nameKey`.
    private(set) var newNames: [String: String] = [:]
    /// The language whose identifiers the names are, which says how they compare.
    private(set) var language: SourceLanguage?

    static let empty = LocalRenameMap()

    private init() {}

    /// `parameters` are name keys, as the scans' names are.
    init(old: RewriteBodyScan, new: RewriteBodyScan, mappings: [StableID: StableID], parameters: Set<String>) {
        language = new.grammar.language
        var forward: [String: Set<String>] = [:]
        var backward: [String: Set<String>] = [:]
        var unmappedOld: Set<String> = []
        var reached: Set<StableID> = []
        for (site, name) in old.bindingSites {
            if let mapped = mappings[site], let newName = new.bindingSites[mapped] {
                forward[name, default: []].insert(newName)
                backward[newName, default: []].insert(name)
                reached.insert(mapped)
            } else {
                unmappedOld.insert(name)
            }
        }
        let unmappedNew = Set(new.bindingSites.filter { !reached.contains($0.key) }.map(\.value))
        for (oldName, targets) in forward {
            guard targets.count == 1, let newName = targets.first, newName != oldName,
                  backward[newName] == [oldName], !unmappedOld.contains(oldName), !unmappedNew.contains(newName),
                  !parameters.contains(oldName), !parameters.contains(newName),
                  !old.mentionedNames.contains(newName), !new.mentionedNames.contains(oldName),
                  !old.nonLocalNames.contains(oldName), !new.nonLocalNames.contains(newName),
                  old.isCovered(oldName), new.isCovered(newName)
            else { continue }
            newNames[oldName] = newName
        }
    }

    var isEmpty: Bool {
        newNames.isEmpty
    }

    /// Whether `newName` is what `oldName` is called in the new body. Names compare as the language compares them.
    func maps(_ oldName: String, to newName: String) -> Bool {
        renamed(oldName) == key(newName)
    }

    /// The key of what `oldName` is called in the new body.
    func renamed(_ oldName: String) -> String {
        let oldKey = key(oldName)
        return newNames[oldKey] ?? oldKey
    }

    /// The key `name` compares by, as its language compares identifiers.
    func key(_ name: String) -> String {
        RewriteGrammar.nameKey(name, language: language)
    }
}

/// The variables a function body names: where each is mentioned and declared, and how far each declaration reaches.
/// Every name is a `RewriteGrammar.nameKey`.
struct RewriteBodyScan {
    /// Where a declaration's name can be used: from `start` to the end of `scope`, outside the `excluded` ranges,
    /// such as its own initializer or the `else` of an `if let`.
    struct Binding {
        let start: Int
        let scope: Range<Int>
        let excluded: [Range<Int>]

        func covers(_ offset: Int) -> Bool {
            offset >= start && scope.contains(offset) && !excluded.contains { $0.contains(offset) }
        }
    }

    /// A declaration's place: the ranges of its scope its name does not reach, and whether its scope is the whole
    /// function.
    private struct Site {
        var excluded: [Range<Int>] = []
        var functionScoped = false

        init(excluded: [Range<Int>] = [], functionScoped: Bool = false) {
            self.excluded = excluded
            self.functionScoped = functionScoped
        }

        init(initializer: SyntaxNode?, functionScoped: Bool = false) {
            let excluded = initializer.map { [RewriteBodyScan.offsets($0.range)] } ?? []
            self.init(excluded: excluded, functionScoped: functionScoped)
        }
    }

    /// Each declaration's identifier, by syntax ID, with its name.
    private(set) var bindingSites: [StableID: String] = [:]
    /// Every leaf's text except a member's after a dot.
    private(set) var mentionedNames: Set<String> = []
    /// Names a Python `global` or `nonlocal` statement lists.
    private(set) var nonLocalNames: Set<String> = []
    /// The offsets of each name's uses in variable positions, apart from its declarations.
    private(set) var uses: [String: [Int]] = [:]
    private(set) var bindings: [String: [Binding]] = [:]
    private(set) var hasDynamicScope = false

    let grammar: RewriteGrammar
    private let body: Range<Int>

    init(body root: SyntaxNode, grammar: RewriteGrammar) {
        self.grammar = grammar
        body = Self.offsets(root.range)
        walk(root)
    }

    /// How many times `name` occurs in a variable position, counting its declarations.
    func occurrences(of name: String) -> Int {
        uses[name, default: []].count + bindings[name, default: []].count
    }

    /// Whether every use of `name` lies where one of its declarations reaches.
    func isCovered(_ name: String) -> Bool {
        let bindings = bindings[name, default: []]
        return uses[name, default: []].allSatisfy { offset in bindings.contains { $0.covers(offset) } }
    }

    private mutating func walk(_ root: SyntaxNode) {
        enum Step {
            case enter(SyntaxNode, variable: Bool, member: Bool)
            case leave
        }
        var pending: [Step] = [.enter(root, variable: true, member: false)]
        var ancestors: [SyntaxNode] = []
        while let step = pending.popLast() {
            guard case let .enter(node, variable, member) = step else {
                ancestors.removeLast()
                continue
            }
            if grammar.rules.commentKinds.contains(node.kind) {
                continue
            }
            if grammar.language == .rust, RewriteGrammar.opaqueRustMacroKinds.contains(node.kind) {
                for token in node.descendants {
                    if grammar.variableKinds.contains(token.kind) {
                        nonLocalNames.insert(grammar.nameKey(token.text))
                    } else if token.kind == "string_literal" || token.kind == "raw_string_literal" {
                        nonLocalNames
                            .formUnion(LanguageBindingRules.formatArgumentNames(in: token.text).map(grammar.nameKey))
                    }
                }
                continue
            }
            if grammar.isScript, node.kind == "with_statement" {
                hasDynamicScope = true
            }
            if node.children.isEmpty {
                record(node, ancestors: ancestors, variable: variable, member: member)
                continue
            }
            if node.kind == "global_statement" || node.kind == "nonlocal_statement" {
                let names = node.children.filter { grammar.variableKinds.contains($0.kind) }
                nonLocalNames.formUnion(names.map { grammar.nameKey($0.text) })
                continue
            }
            ancestors.append(node)
            pending.append(.leave)
            let children = grammar.significantChildren(of: node)
            for index in children.indices.reversed() {
                let child = children[index]
                let previous = index > 0 ? children[index - 1] : nil
                let isName = grammar.isNameContext(child, in: node, after: previous)
                let isMember = member || grammar.isMember(after: previous) || grammar.isLabel(child, in: node)
                pending.append(.enter(child, variable: variable && !isName, member: isMember))
            }
        }
    }

    private mutating func record(_ leaf: SyntaxNode, ancestors: [SyntaxNode], variable: Bool, member: Bool) {
        let text = grammar.nameKey(leaf.text)
        // A Rust format string's `{total}` reads `total`, so it holds the name as a use would.
        if grammar.language == .rust, leaf.kind == "string_content" {
            mentionedNames.formUnion(LanguageBindingRules.formatArgumentNames(in: leaf.text).map(grammar.nameKey))
        }
        if !member, !text.isEmpty {
            mentionedNames.insert(text)
        }
        // A script's shorthand property `{ t }` reads the variable `t` as well as naming the key.
        let isShorthand = leaf.kind == "shorthand_property_identifier"
        guard variable, grammar.variableKinds.contains(leaf.kind) || isShorthand else { return }
        if let binding = binding(of: leaf, ancestors: ancestors) {
            bindingSites[leaf.id] = text
            bindings[text, default: []].append(binding)
        } else {
            uses[text, default: []].append(leaf.range.start.utf16Offset)
        }
    }

    // MARK: Declarations

    /// The declaration `leaf` names, or nil when it is a use.
    private func binding(of leaf: SyntaxNode, ancestors: [SyntaxNode]) -> Binding? {
        guard let parent = ancestors.last else { return nil }
        let grandparent = ancestors.dropLast().last
        let site: Site? = switch grammar.language {
        case .swift: swiftDeclaration(of: leaf, grandparent: grandparent, ancestors: ancestors)
        case .javascript, .typescript: scriptDeclaration(of: leaf, parent: parent, grandparent: grandparent)
        case .go: goDeclaration(of: leaf, parent: parent, grandparent: grandparent)
        case .python: pythonDeclaration(of: leaf, parent: parent, grandparent: grandparent)
        case .rust: rustDeclaration(of: leaf, ancestors: ancestors)
        }
        guard let site else { return nil }
        if site.functionScoped || grammar.scopeKinds.isEmpty {
            return Binding(start: body.lowerBound, scope: body, excluded: [])
        }
        let scope = ancestors.last { grammar.scopeKinds.contains($0.kind) }.map { Self.offsets($0.range) } ?? body
        return Binding(start: leaf.range.start.utf16Offset, scope: scope, excluded: site.excluded)
    }

    private func swiftDeclaration(of leaf: SyntaxNode, grandparent: SyntaxNode?, ancestors: [SyntaxNode]) -> Site? {
        // The statement whose condition holds the leaf, directly or in case patterns.
        var index = ancestors.count - 1
        while index >= 0, ancestors[index].kind == "pattern" {
            index -= 1
        }
        if index >= 0, ["if_statement", "guard_statement", "while_statement"].contains(ancestors[index].kind) {
            let top = index + 1 < ancestors.count ? ancestors[index + 1] : leaf
            return swiftConditionalBinding(of: leaf, in: ancestors[index], top: top)
        }
        guard leaf.fieldName == "bound_identifier" else { return nil }
        if grandparent?.kind == "property_declaration" {
            return Site(initializer: grandparent?.firstChild(fieldName: "value"))
        }
        let loop = ancestors.last { $0.kind == "for_statement" }
        return Site(initializer: loop?.firstChild(fieldName: "collection"))
    }

    /// A name an `if`, `guard` or `while` condition binds: `x` in `let x = value`, or in a case pattern such as
    /// `case let .some(x) = value` or `case .some(let x) = value`. The binding does not reach its own initializer,
    /// nor the statement's `else`. `top` is the statement's child that holds the leaf.
    private func swiftConditionalBinding(of leaf: SyntaxNode, in statement: SyntaxNode, top: SyntaxNode) -> Site? {
        let children = grammar.significantChildren(of: statement)
        guard let position = children.firstIndex(where: { $0.id == top.id }) else { return nil }
        let isBinding: Bool = if leaf.fieldName == "bound_identifier" {
            // The shorthand `if let x` reads the `x` it unwraps.
            top.id != leaf.id || (position + 1 < children.count && children[position + 1].text == "=")
        } else if top.kind == "pattern",
                  let clause = children[..<position].lastIndex(where: { !$0.isNamed && $0.text == "case" })
        {
            // Without a `let` or `var`, `case .some(x)` compares with `x`.
            children[clause ..< position].contains { $0.kind == "value_binding_pattern" }
        } else {
            false
        }
        guard isBinding, let equals = children[position...].firstIndex(where: { !$0.isNamed && $0.text == "=" }),
              equals + 1 < children.count
        else { return nil }
        var excluded = [Self.offsets(children[equals + 1].range)]
        if let otherwise = children.first(where: { $0.kind == "else" }) {
            let start = otherwise.range.start.utf16Offset
            excluded.append(start ..< max(start, statement.range.end.utf16Offset))
        }
        return Site(excluded: excluded)
    }

    private func scriptDeclaration(of leaf: SyntaxNode, parent: SyntaxNode, grandparent: SyntaxNode?) -> Site? {
        switch (parent.kind, leaf.fieldName) {
        case ("variable_declarator", "name"?):
            return Site(
                initializer: parent.firstChild(fieldName: "value"),
                functionScoped: grandparent?.kind == "variable_declaration"
            )
        case ("for_in_statement", "left"?):
            guard let kind = parent.firstChild(fieldName: "kind") else { return nil }
            return Site(initializer: parent.firstChild(fieldName: "right"), functionScoped: kind.text == "var")
        case ("catch_clause", "parameter"?):
            return Site()
        default:
            return nil
        }
    }

    private func goDeclaration(of leaf: SyntaxNode, parent: SyntaxNode, grandparent: SyntaxNode?) -> Site? {
        if parent.kind == "expression_list", parent.fieldName == "left", let grandparent,
           grandparent.kind == "short_var_declaration"
           || (grandparent.kind == "range_clause" && grandparent.children.contains { $0.text == ":=" })
        {
            return Site(initializer: grandparent.firstChild(fieldName: "right"))
        }
        if parent.kind == "var_spec" || parent.kind == "const_spec", leaf.fieldName == "name" {
            return Site(initializer: parent.firstChild(fieldName: "value"))
        }
        return nil
    }

    private func pythonDeclaration(of leaf: SyntaxNode, parent: SyntaxNode, grandparent: SyntaxNode?) -> Site? {
        let targets: Set = ["assignment", "augmented_assignment", "for_statement"]
        if targets.contains(parent.kind), leaf.fieldName == "left" {
            return Site(functionScoped: true)
        }
        if parent.kind == "pattern_list" || parent.kind == "tuple_pattern", parent.fieldName == "left",
           let grandparent, targets.contains(grandparent.kind)
        {
            return Site(functionScoped: true)
        }
        return parent.kind == "as_pattern_target" ? Site(functionScoped: true) : nil
    }

    /// A name a Rust pattern binds: in a `let`, `if let` or `while let`, which it does not reach in its own value
    /// (nor an `if let`'s `else`), a `for`, a match arm, or a closure's parameters. A capitalized name in a pattern is
    /// a constant or a variant it compares.
    private func rustDeclaration(of leaf: SyntaxNode, ancestors: [SyntaxNode]) -> Site? {
        guard leaf.kind == "identifier" else { return nil }
        var index = ancestors.count - 1
        var top = leaf
        while index >= 0, Self.rustPatternKinds.contains(ancestors[index].kind), top.fieldName != "type" {
            top = ancestors[index]
            index -= 1
        }
        guard index >= 0, top.fieldName != "type", top.fieldName != "name" else { return nil }
        let construct = ancestors[index]
        if leaf.text.first?.isUppercase == true, construct.kind != "let_declaration",
           !ancestors[index...].contains(where: { $0.kind == "mut_pattern" || $0.kind == "ref_pattern" })
        {
            return nil
        }
        switch construct.kind {
        case "let_declaration" where top.fieldName == "pattern":
            return Site(excluded: ["value", "alternative"].compactMap { construct.firstChild(fieldName: $0) }
                .map { Self.offsets($0.range) })
        case "let_condition" where top.fieldName == "pattern":
            var excluded = construct.firstChild(fieldName: "value").map { [Self.offsets($0.range)] } ?? []
            if let statement = ancestors[..<index].last(where: { $0.kind == "if_expression" }),
               let otherwise = statement.firstChild(fieldName: "alternative")
            {
                excluded.append(Self.offsets(otherwise.range))
            }
            return Site(excluded: excluded)
        case "for_expression" where top.fieldName == "pattern":
            return Site(initializer: construct.firstChild(fieldName: "value"))
        case "match_pattern" where top.fieldName != "condition", "closure_parameters":
            return Site()
        case "parameter"
            where top.fieldName == "pattern" && index > 0 && ancestors[index - 1].kind == "closure_parameters":
            return Site()
        default:
            return nil
        }
    }

    private static let rustPatternKinds: Set<String> = [
        "tuple_pattern", "tuple_struct_pattern", "struct_pattern", "field_pattern", "mut_pattern", "ref_pattern",
        "captured_pattern", "or_pattern", "slice_pattern", "reference_pattern"
    ]

    fileprivate static func offsets(_ range: SourceRange) -> Range<Int> {
        range.start.utf16Offset ..< max(range.start.utf16Offset, range.end.utf16Offset)
    }
}
