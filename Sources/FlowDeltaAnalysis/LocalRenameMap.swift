import FlowDeltaCore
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

    static let empty = LocalRenameMap()

    private init() {}

    /// `parameters` are name keys, as the scans' names are.
    init(old: RewriteBodyScan, new: RewriteBodyScan, mappings: [StableID: StableID], parameters: Set<String>) {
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

    /// Whether `newName` is what `oldName` is called in the new body. Names compare by Unicode scalars.
    func maps(_ oldName: String, to newName: String) -> Bool {
        targetKey(for: oldName) == RewriteGrammar.nameKey(newName)
    }

    func targetKey(for oldName: String) -> String {
        let oldKey = RewriteGrammar.nameKey(oldName)
        return newNames[oldKey] ?? oldKey
    }
}

/// The variables a function body names: where each is mentioned and declared, and how far each declaration reaches.
/// Every name is a `RewriteGrammar.nameKey`.
struct RewriteBodyScan {
    /// Where a declaration's name can be used: from `start` to the end of `scope`, outside its own initializer.
    struct Binding {
        let start: Int
        let scope: Range<Int>
        let initializer: Range<Int>?

        func covers(_ offset: Int) -> Bool {
            offset >= start && scope.contains(offset) && initializer?.contains(offset) != true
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

    private let grammar: RewriteGrammar
    private let body: Range<Int>

    init(body root: SyntaxNode, grammar: RewriteGrammar) {
        self.grammar = grammar
        body = Self.offsets(root.range)
        walk(root, ancestors: [], variable: true, member: false)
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

    private mutating func walk(_ node: SyntaxNode, ancestors: [SyntaxNode], variable: Bool, member: Bool) {
        if grammar.rules.commentKinds.contains(node.kind) {
            return
        }
        if grammar.isScript, node.kind == "with_statement" {
            hasDynamicScope = true
        }
        if node.children.isEmpty {
            record(node, ancestors: ancestors, variable: variable, member: member)
            return
        }
        if node.kind == "global_statement" || node.kind == "nonlocal_statement" {
            let names = node.children.filter { grammar.variableKinds.contains($0.kind) }
            nonLocalNames.formUnion(names.map { RewriteGrammar.nameKey($0.text) })
            return
        }
        let path = ancestors + [node]
        var previous: SyntaxNode?
        for child in node.children where !grammar.rules.commentKinds.contains(child.kind) {
            let isName = grammar.isNameContext(child, in: node, after: previous)
            let isMember = member || grammar.isMember(after: previous) || grammar.isLabel(child, in: node)
            walk(child, ancestors: path, variable: variable && !isName, member: isMember)
            previous = child
        }
    }

    private mutating func record(_ leaf: SyntaxNode, ancestors: [SyntaxNode], variable: Bool, member: Bool) {
        let text = RewriteGrammar.nameKey(leaf.text)
        if !member, !text.isEmpty {
            mentionedNames.insert(text)
        }
        guard variable, grammar.variableKinds.contains(leaf.kind) else { return }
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
        let site: (initializer: SyntaxNode?, functionScoped: Bool)? = switch grammar.language {
        case .swift: swiftDeclaration(of: leaf, parent: parent, grandparent: grandparent, ancestors: ancestors)
        case .javascript, .typescript: scriptDeclaration(of: leaf, parent: parent, grandparent: grandparent)
        case .go: goDeclaration(of: leaf, parent: parent, grandparent: grandparent)
        case .python: pythonDeclaration(of: leaf, parent: parent, grandparent: grandparent)
        }
        guard let site else { return nil }
        if site.functionScoped || grammar.scopeKinds.isEmpty {
            return Binding(start: body.lowerBound, scope: body, initializer: nil)
        }
        let scope = ancestors.last { grammar.scopeKinds.contains($0.kind) }.map { Self.offsets($0.range) } ?? body
        return Binding(
            start: leaf.range.start.utf16Offset,
            scope: scope,
            initializer: site.initializer.map { Self.offsets($0.range) }
        )
    }

    private func swiftDeclaration(
        of leaf: SyntaxNode, parent: SyntaxNode, grandparent: SyntaxNode?, ancestors: [SyntaxNode]
    ) -> (initializer: SyntaxNode?, functionScoped: Bool)? {
        guard leaf.fieldName == "bound_identifier" else { return nil }
        if ["if_statement", "guard_statement", "while_statement"].contains(parent.kind) {
            // `if let x = value` binds `x`; the shorthand `if let x` reads the `x` it unwraps.
            let children = grammar.significantChildren(of: parent)
            guard let index = children.firstIndex(where: { $0.id == leaf.id }), index + 2 < children.count,
                  !children[index + 1].isNamed, children[index + 1].text == "="
            else { return nil }
            return (children[index + 2], false)
        }
        if grandparent?.kind == "property_declaration" {
            return (grandparent?.firstChild(fieldName: "value"), false)
        }
        let loop = ancestors.last { $0.kind == "for_statement" }
        return (loop?.firstChild(fieldName: "collection"), false)
    }

    private func scriptDeclaration(
        of leaf: SyntaxNode, parent: SyntaxNode, grandparent: SyntaxNode?
    ) -> (initializer: SyntaxNode?, functionScoped: Bool)? {
        switch (parent.kind, leaf.fieldName) {
        case ("variable_declarator", "name"?):
            return (parent.firstChild(fieldName: "value"), grandparent?.kind == "variable_declaration")
        case ("for_in_statement", "left"?):
            guard let kind = parent.firstChild(fieldName: "kind") else { return nil }
            return (parent.firstChild(fieldName: "right"), kind.text == "var")
        case ("catch_clause", "parameter"?):
            return (nil, false)
        default:
            return nil
        }
    }

    private func goDeclaration(
        of leaf: SyntaxNode, parent: SyntaxNode, grandparent: SyntaxNode?
    ) -> (initializer: SyntaxNode?, functionScoped: Bool)? {
        if parent.kind == "expression_list", parent.fieldName == "left", let grandparent,
           grandparent.kind == "short_var_declaration"
           || (grandparent.kind == "range_clause" && grandparent.children.contains { $0.text == ":=" })
        {
            return (grandparent.firstChild(fieldName: "right"), false)
        }
        if parent.kind == "var_spec" || parent.kind == "const_spec", leaf.fieldName == "name" {
            return (parent.firstChild(fieldName: "value"), false)
        }
        return nil
    }

    private func pythonDeclaration(
        of leaf: SyntaxNode, parent: SyntaxNode, grandparent: SyntaxNode?
    ) -> (initializer: SyntaxNode?, functionScoped: Bool)? {
        let targets: Set = ["assignment", "augmented_assignment", "for_statement"]
        if targets.contains(parent.kind), leaf.fieldName == "left" {
            return (nil, true)
        }
        if parent.kind == "pattern_list" || parent.kind == "tuple_pattern", parent.fieldName == "left",
           let grandparent, targets.contains(grandparent.kind)
        {
            return (nil, true)
        }
        return parent.kind == "as_pattern_target" ? (nil, true) : nil
    }

    private static func offsets(_ range: SourceRange) -> Range<Int> {
        range.start.utf16Offset ..< max(range.start.utf16Offset, range.end.utf16Offset)
    }
}
