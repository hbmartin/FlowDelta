import FlowDeltaCore
import FlowDeltaFlow
import FlowDeltaParse
import Foundation

/// Decides whether a paired node changed and, when it did, whether the change is noise. It compares the tokens of
/// the node's syntax, because labels collapse whitespace and are truncated.
struct FlowNoiseClassifier {
    enum TokenRole: Hashable {
        case syntax
        case literal
        case statementTerminator
    }

    struct Token: Hashable {
        let text: String
        let kind: String?
        let role: TokenRole
        /// A parenthesis of a group that a condition can drop: one around a whole header, or around nothing but
        /// another group. It takes no part in equality.
        let isOptionalParenthesis: Bool

        init(_ text: String, kind: String? = nil, role: TokenRole = .syntax, isOptionalParenthesis: Bool = false) {
            self.text = text
            self.kind = kind
            self.role = role
            self.isOptionalParenthesis = isOptionalParenthesis
        }

        var syntaxText: String? {
            role == .literal ? nil : text
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.kind == rhs.kind && lhs.role == rhs.role && lhs.text.utf8.elementsEqual(rhs.text.utf8)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(kind)
            hasher.combine(role)
            hasher.combine(text.utf8.count)
            for byte in text.utf8 {
                hasher.combine(byte)
            }
        }
    }

    enum BoundaryKind: Hashable {
        case start(kind: String, field: String?)
        case end
    }

    struct StatementBoundary: Hashable {
        let kind: BoundaryKind
        let position: Int
    }

    struct NodeSyntax: Hashable {
        var tokens: [Token] = []
        var statementBoundaries: [StatementBoundary] = []

        func keepingTokens(at indices: [Int]) -> NodeSyntax {
            // Map every gap in the original stream to its position after optional tokens are removed.
            var positions = [0]
            var kept = 0
            for index in tokens.indices {
                if kept < indices.count, index == indices[kept] {
                    kept += 1
                }
                positions.append(kept)
            }
            return NodeSyntax(
                tokens: indices.map { tokens[$0] },
                statementBoundaries: statementBoundaries.map {
                    StatementBoundary(kind: $0.kind, position: positions[$0.position])
                }
            )
        }
    }

    /// A body's syntax by ID, with each node's parent.
    struct SyntaxIndex {
        private(set) var nodes: [StableID: SyntaxNode] = [:]
        private(set) var parents: [StableID: StableID] = [:]

        init(_ body: SyntaxNode?) {
            guard let body else { return }
            var pending = [body]
            nodes[body.id] = body
            while let node = pending.popLast() {
                for child in node.children where nodes[child.id] == nil {
                    nodes[child.id] = child
                    parents[child.id] = node.id
                    pending.append(child)
                }
            }
        }
    }

    /// A syntax subtree that a node compares, with the parent it is read under (nil for a root the node lists).
    struct ComparedSyntax {
        let node: SyntaxNode
        let parent: SyntaxNode?
    }

    private let rules: LanguageNoiseRules?
    private let language: SourceLanguage?
    private let profile: LanguageProfile?
    private let oldSyntax: SyntaxIndex
    private let newSyntax: SyntaxIndex

    init(entityChange: EntityChange) {
        let path = entityChange.new?.path ?? entityChange.old?.path
        let profile = path.flatMap(SourceLanguage.init(path:)).map { LanguageProfile.profile(for: $0) }
        rules = profile?.noise
        language = profile?.language
        self.profile = profile
        oldSyntax = SyntaxIndex(entityChange.old?.body)
        newSyntax = SyntaxIndex(entityChange.new?.body)
    }

    /// The parsed match that owns this arm. Syntax ancestry distinguishes nested matches and repeated patterns.
    func rustMatchOwner(of arm: FlowNode, onTarget: Bool) -> StableID? {
        guard language == .rust, arm.kind == .switchCase, var id = arm.syntaxIDs.first else { return nil }
        let index = onTarget ? newSyntax : oldSyntax
        while let syntax = index.nodes[id] {
            if syntax.kind == "match_expression" {
                return id
            }
            guard let parent = index.parents[id] else { return nil }
            id = parent
        }
        return nil
    }

    func classify(old: FlowNode, new: FlowNode) -> (state: DeltaState, noise: FlowNoiseLevel?) {
        guard old.kind == new.kind else { return (.modified, nil) }
        guard let rules,
              let oldSyntax = nodeSyntax(of: old, in: oldSyntax, rules: rules),
              let newSyntax = nodeSyntax(of: new, in: newSyntax, rules: rules)
        else {
            return (old.label == new.label ? .retained : .modified, nil)
        }
        if oldSyntax.tokens == newSyntax.tokens, oldSyntax.statementBoundaries == newSyntax.statementBoundaries {
            return old.label == new.label ? (.retained, nil) : (.modified, .formatting)
        }
        // Equal labels with different tokens are an edit past the label's truncation point.
        return (
            .modified,
            Self.hasSameOptionalSyntax(oldSyntax, newSyntax, rules: rules, isCondition: old.kind == .condition)
                ? .optionalSyntax : nil
        )
    }

    private static func hasSameOptionalSyntax(
        _ old: NodeSyntax,
        _ new: NodeSyntax,
        rules: LanguageNoiseRules,
        isCondition: Bool
    ) -> Bool {
        let old = old.keepingTokens(at: significantIndices(old.tokens, rules: rules, isCondition: isCondition))
        let new = new.keepingTokens(at: significantIndices(new.tokens, rules: rules, isCondition: isCondition))
        return old.tokens == new.tokens && old.statementBoundaries == new.statementBoundaries
    }

    /// A complete body comparison for edits that left both flow graphs unchanged.
    static func hasCosmeticBodyChange(_ change: EntityChange) -> Bool {
        guard let old = change.old?.body, let new = change.new?.body,
              !old.hasError, !new.hasError, let path = change.new?.path, let language = SourceLanguage(path: path)
        else { return false }
        let rules = LanguageProfile.profile(for: language).noise
        let options = CollectionOptions(rules: rules, language: language, unwrapSimpleIfArms: true)
        var before = NodeSyntax()
        var after = NodeSyntax()
        collectSyntax(of: old, parent: nil, options: options, into: &before)
        collectSyntax(of: new, parent: nil, options: options, into: &after)
        return hasSameOptionalSyntax(before, after, rules: rules, isCondition: false)
    }

    static func level(old: [Token], new: [Token], rules: LanguageNoiseRules, isCondition: Bool) -> FlowNoiseLevel? {
        if old == new {
            return .formatting
        }
        let optionalOld = withoutOptionalSyntax(old, rules: rules, isCondition: isCondition)
        let optionalNew = withoutOptionalSyntax(new, rules: rules, isCondition: isCondition)
        if optionalOld == optionalNew {
            return .optionalSyntax
        }
        return nil
    }

    /// The token for a comma that makes a one-element tuple. It never equals an optional `,`.
    static let tupleComma = ",(one-element tuple)"

    /// Drops optional tokens, optional receivers, trailing commas and every pair of parentheses around a whole
    /// condition.
    /// A comma right after an opening bracket or another comma is an array hole and stays.
    static func withoutOptionalSyntax(_ tokens: [Token], rules: LanguageNoiseRules, isCondition: Bool) -> [Token] {
        significantIndices(tokens, rules: rules, isCondition: isCondition).map { tokens[$0] }
    }

    private static func significantIndices(
        _ tokens: [Token],
        rules: LanguageNoiseRules,
        isCondition: Bool
    ) -> [Int] {
        var result: [Int] = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            let next = index + 1 < tokens.count ? tokens[index + 1].syntaxText : nil
            let previous = index > 0 ? tokens[index - 1].syntaxText : nil
            defer { index += 1 }
            guard let syntax = token.syntaxText else {
                result.append(index)
                continue
            }
            if token.role == .statementTerminator, rules.optionalTokens.contains(syntax) {
                continue
            }
            if isCondition, token.isOptionalParenthesis {
                continue
            }
            // `self.value` is `value`, but `other.self.value` keeps its `self`.
            if rules.optionalReceivers.contains(syntax), next == ".", previous != "." {
                index += 1
                continue
            }
            if rules.allowsTrailingCommas, syntax == ",", let next, [")", "]", "}"].contains(next),
               index > 0, !["(", "[", "{", ","].contains(previous ?? "")
            {
                continue
            }
            result.append(index)
        }
        // Grouping a whole condition changes nothing, however many times it is grouped: `if ((a))` is `if (a)`.
        while isCondition, let first = result.first, let last = result.last,
              tokens[first].syntaxText == "(", tokens[last].syntaxText == ")",
              closingIndex(ofOpeningAt: 0, in: result.map { tokens[$0].syntaxText }) == result.count - 1
        {
            result = Array(result.dropFirst().dropLast())
        }
        return result
    }

    private static func closingIndex(ofOpeningAt start: Int, in tokens: [String?]) -> Int? {
        var depth = 0
        for index in start ..< tokens.count {
            if tokens[index] == "(" {
                depth += 1
            } else if tokens[index] == ")" {
                depth -= 1
                if depth == 0 {
                    return index
                }
            }
        }
        return nil
    }

    /// The node's syntax in source order, or nil when any of its syntax is missing.
    private func nodeSyntax(
        of node: FlowNode,
        in syntax: SyntaxIndex,
        rules: LanguageNoiseRules
    ) -> NodeSyntax? {
        guard let compared = comparedSyntax(of: node, in: syntax) else { return nil }
        var result = NodeSyntax()
        let options = CollectionOptions(rules: rules, language: language)
        for item in compared {
            Self.collectSyntax(of: item.node, parent: item.parent, options: options, into: &result)
        }
        return result
    }

    /// The subtrees a node compares, in source order, or nil when any of its syntax is missing.
    ///
    /// A node's roots are the syntax it lists whose parent it does not list; a root can share its range with its
    /// only child, so containment is read from the tree, not from ranges. A decision, case or catch node compares
    /// only its header: a loop's decision reads its loop header, and a node that lists its whole `if`, `switch`,
    /// case or catch construct, as graphs made before 0.4 do, reads that construct's header. A loop's join lists
    /// its loop for navigation but compares nothing.
    func comparedSyntax(of node: FlowNode, onTarget: Bool) -> [ComparedSyntax]? {
        comparedSyntax(of: node, in: onTarget ? newSyntax : oldSyntax)
    }

    private func comparedSyntax(of node: FlowNode, in syntax: SyntaxIndex) -> [ComparedSyntax]? {
        var listed: Set<StableID> = []
        var roots: [SyntaxNode] = []
        for id in node.syntaxIDs {
            guard let root = syntax.nodes[id] else { return nil }
            roots.append(root)
            listed.insert(id)
        }
        var seen: Set<StableID> = []
        let outermost = roots.filter { root in
            syntax.parents[root.id].map { listed.contains($0) } != true && seen.insert(root.id).inserted
        }
        var result: [ComparedSyntax] = []
        for root in outermost
            .sorted(by: { ($0.range.start.utf16Offset, $0.id) < ($1.range.start.utf16Offset, $1.id) })
        {
            if let profile, profile.loopKinds.contains(root.kind) {
                // Loop joins carry the loop's range for navigation, but execute none of its syntax.
                if node.kind == .condition {
                    result += root.flowLoopHeader(in: profile).joined().map { ComparedSyntax(node: $0, parent: root) }
                }
            } else if node.kind == .switchCase, let header = root.flowCaseHeader {
                result += header.map { ComparedSyntax(node: $0, parent: root) }
            } else if let header = constructHeader(of: root, node: node) {
                result += header.map { ComparedSyntax(node: $0, parent: nil) }
            } else {
                result.append(ComparedSyntax(node: root, parent: nil))
            }
        }
        return result
    }

    /// The header of a construct that a decision, case or catch node lists as its only syntax, or nil when the node
    /// lists something else. A node made since 0.4 lists its header's roots and their descendants instead.
    private func constructHeader(of root: SyntaxNode, node: FlowNode) -> [SyntaxNode]? {
        guard let language, node.syntaxIDs == [root.id], !root.children.isEmpty,
              node.kind == .condition || node.kind == .switchCase || node.kind == .catchBlock
        else { return nil }
        let header = FlowHeaderSyntax.roots(of: root, language: language)
        return header.isEmpty ? nil : header
    }

    func statementIdentity(of node: FlowNode, onTarget: Bool) -> NodeSyntax? {
        guard node.kind == .basicBlock, let rules,
              let syntax = nodeSyntax(of: node, in: onTarget ? newSyntax : oldSyntax, rules: rules),
              !syntax.tokens.isEmpty
        else { return nil }
        return syntax.keepingTokens(at: Self.significantIndices(syntax.tokens, rules: rules, isCondition: false))
    }

    static func tokens(of node: SyntaxNode, rules: LanguageNoiseRules) -> [Token] {
        var result = NodeSyntax()
        collectSyntax(of: node, parent: nil, options: CollectionOptions(rules: rules), into: &result)
        return result.tokens
    }

    private static let terminatedStatements: Set<String> = [
        "break_statement", "continue_statement", "debugger_statement", "do_statement", "export_statement",
        "expression_statement", "import_statement", "lexical_declaration", "return_statement", "throw_statement",
        "type_alias_declaration", "variable_declaration"
    ]

    private static let statementLists: Set<String> = ["block", "source_file", "statement_block", "statements"]

    private static let typeMembers: Set<String> = [
        "property_signature", "method_signature", "call_signature", "construct_signature", "index_signature",
        "export_statement"
    ]

    private static let classFields: Set<String> = ["field_definition", "public_field_definition"]

    private static let goCases: Set<String> = ["expression_case", "type_case", "communication_case", "default_case"]

    private static let simpleIfArms: Set<String> = [
        "expression_statement", "return_statement", "throw_statement", "break_statement", "continue_statement",
        "debugger_statement"
    ]

    private struct CollectionOptions {
        let rules: LanguageNoiseRules
        var language: SourceLanguage?
        var unwrapSimpleIfArms = false
    }

    /// A node whose syntax is still to be collected, with what its parent decided about it.
    private struct PendingSyntax {
        let node: SyntaxNode
        let parent: SyntaxNode?
        var fieldOverride: String?
        var isMemberTerminator = false
    }

    /// One step of collecting a subtree's syntax: a node to read, a token to append, or a statement's end.
    private enum CollectionStep {
        case node(PendingSyntax)
        case token(Token)
        case statementEnd
    }

    /// Appends the tokens and statement boundaries of `node`'s subtree to `result` in source order. The walk keeps
    /// its own stack, so a deeply nested subtree cannot overflow the thread's.
    private static func collectSyntax(
        of node: SyntaxNode,
        parent: SyntaxNode?,
        options: CollectionOptions,
        into result: inout NodeSyntax
    ) {
        var pending = [CollectionStep.node(PendingSyntax(node: node, parent: parent))]
        while let step = pending.popLast() {
            switch step {
            case let .node(node):
                let start = pending.count
                collect(node, options: options, into: &result, then: &pending)
                pending[start...].reverse()
            case let .token(token):
                result.tokens.append(token)
            case .statementEnd:
                result.statementBoundaries.append(StatementBoundary(kind: .end, position: result.tokens.count))
            }
        }
    }

    /// Appends what `pending`'s node contributes before its children to `result`, and the steps that follow it, in
    /// source order, to `steps`.
    private static func collect(
        _ pending: PendingSyntax,
        options: CollectionOptions,
        into result: inout NodeSyntax,
        then steps: inout [CollectionStep]
    ) {
        let (node, parent) = (pending.node, pending.parent)
        let rules = options.rules
        if rules.commentKinds.contains(node.kind) {
            return
        }
        if options.language == .rust, let text = node.opaqueRustMacroText {
            result.tokens.append(Token(text, kind: node.kind, role: .literal))
            return
        }
        if rules.literalKinds.contains(node.kind) {
            if let text = literalToken(of: node) {
                result.tokens.append(Token(text, kind: node.kind, role: .literal))
            }
            return
        }
        if options.unwrapSimpleIfArms,
           options.language == .javascript || options.language == .typescript,
           let statement = singleIfArm(node, parent: parent, rules: rules)
        {
            steps.append(.node(PendingSyntax(node: statement, parent: parent, fieldOverride: node.fieldName)))
            return
        }
        let isStatementBoundary = node.kind.hasSuffix("_statement") || node.kind.hasSuffix("_declaration")
            || statementLists.contains(node.kind) || node.kind == "else_clause"
            || typeMembers.contains(node.kind) || classFields.contains(node.kind)
            || node.flowCaseHeader != nil
        if isStatementBoundary {
            let field = parent == nil ? nil : pending.fieldOverride ?? node.fieldName
            result.statementBoundaries.append(StatementBoundary(
                kind: .start(kind: node.kind, field: field),
                position: result.tokens.count
            ))
        }
        if node.children.isEmpty {
            appendLeaf(pending, into: &result)
        } else {
            appendChildren(of: node, parent: parent, options: options, to: &steps)
        }
        if isStatementBoundary {
            steps.append(.statementEnd)
        }
    }

    /// Appends a leaf's token, unless it is only whitespace.
    private static func appendLeaf(_ pending: PendingSyntax, into result: inout NodeSyntax) {
        let node = pending.node
        let text = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let terminator = text == ";" && !node.isNamed && (pending.isMemberTerminator || pending.parent.map {
            $0.fieldName != "initializer"
                && (terminatedStatements.contains($0.kind) || statementLists.contains($0.kind))
        } == true)
        result.tokens.append(Token(text, kind: node.kind, role: terminator ? .statementTerminator : .syntax))
    }

    /// Appends the steps of `node`'s children in source order: a singleton tuple's comma and a group's optional
    /// parentheses as tokens, every other child as a node to read.
    private static func appendChildren(
        of node: SyntaxNode,
        parent: SyntaxNode?,
        options: CollectionOptions,
        to steps: inout [CollectionStep]
    ) {
        let rules = options.rules
        let tupleComma = singletonTupleComma(in: node, rules: rules)
        let hasOptionalParentheses = isOptionalGroup(node, parent: parent, rules: rules)
        var previous: SyntaxNode?
        for index in node.children.indices {
            let child = node.children[index]
            if index == tupleComma {
                steps.append(.token(Token(Self.tupleComma, kind: ",")))
            } else if hasOptionalParentheses, child.children.isEmpty, !child.isNamed,
                      child.text == "(" || child.text == ")"
            {
                steps.append(.token(Token(child.text, kind: child.kind, isOptionalParenthesis: true)))
            } else {
                steps.append(.node(PendingSyntax(
                    node: child,
                    parent: node,
                    isMemberTerminator: child.kind == ";" && isOptionalSeparator(
                        in: node, after: previous, language: options.language
                    )
                )))
            }
            if !rules.commentKinds.contains(child.kind) {
                previous = child
            }
        }
    }

    /// Whether `node` only groups one expression: `(e)`, or Swift's one-element tuple without a label.
    private static func isGroup(_ node: SyntaxNode, rules: LanguageNoiseRules) -> Bool {
        guard node.kind == "parenthesized_expression" || node.kind == "tuple_expression" else { return false }
        let children = node.children.filter { !rules.commentKinds.contains($0.kind) }
        return children.count == 3 && children[0].text == "(" && children[2].text == ")"
            && children[1].fieldName != "name"
    }

    /// Whether `node` is a group a condition can drop: a header root a node lists, a statement's direct child such
    /// as a loop's condition, or the only content of another group. Grouping a whole expression never changes it.
    private static func isOptionalGroup(_ node: SyntaxNode, parent: SyntaxNode?, rules: LanguageNoiseRules) -> Bool {
        guard isGroup(node, rules: rules) else { return false }
        guard let parent else { return true }
        return parent.kind.hasSuffix("_statement") || isGroup(parent, rules: rules)
    }

    private static func isOptionalSeparator(
        in node: SyntaxNode,
        after previous: SyntaxNode?,
        language: SourceLanguage?
    ) -> Bool {
        guard let previous, previous.isNamed else { return false }
        switch (language, node.kind) {
        case (.typescript, "object_type"), (.typescript, "interface_body"):
            return typeMembers.contains(previous.kind)
        case (.javascript, "class_body"), (.typescript, "class_body"):
            return classFields.contains(previous.kind)
        case (.go, _):
            return goCases.contains(node.kind)
        default:
            return false
        }
    }

    private static func singleIfArm(_ node: SyntaxNode, parent: SyntaxNode?, rules: LanguageNoiseRules) -> SyntaxNode? {
        guard node.kind == "statement_block",
              parent?.kind == "if_statement" && node.fieldName == "consequence" || parent?.kind == "else_clause"
        else { return nil }
        let statements = node.children.filter { $0.isNamed && !rules.commentKinds.contains($0.kind) }
        guard statements.count == 1, let statement = statements.first, simpleIfArms.contains(statement.kind)
        else { return nil }
        return statement
    }

    /// A literal's text as one token, or nil for JSX text that renders nothing.
    static func literalToken(of node: SyntaxNode) -> String? {
        guard node.kind == "jsx_text" else { return node.text }
        let rendered = renderedJSXText(node.text)
        return rendered.isEmpty ? nil : rendered
    }

    /// JSX text as React renders it: tabs become spaces, whitespace touching a line break is dropped, lines left
    /// empty disappear, and the rest join with one space. Spaces within a line stay.
    static func renderedJSXText(_ text: String) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.replacingOccurrences(of: "\t", with: " ") }
        let lastNonEmpty = lines.lastIndex { $0.contains { $0 != " " } }
        var rendered = ""
        for (index, line) in lines.enumerated() {
            var trimmed = Substring(line)
            if index > 0 {
                trimmed = trimmed.drop { $0 == " " }
            }
            if index < lines.count - 1 {
                while trimmed.last == " " {
                    trimmed = trimmed.dropLast()
                }
            }
            guard !trimmed.isEmpty else { continue }
            rendered += trimmed
            if index != lastNonEmpty {
                rendered += " "
            }
        }
        return rendered
    }

    /// The index of the comma that makes `node` a one-element tuple: its only comma, right before its closing bracket.
    private static func singletonTupleComma(in node: SyntaxNode, rules: LanguageNoiseRules) -> Int? {
        guard rules.singletonTupleKinds.contains(node.kind) else { return nil }
        let significant = node.children.indices.filter { !rules.commentKinds.contains(node.children[$0].kind) }
        let commas = significant.filter { node.children[$0].children.isEmpty && node.children[$0].text == "," }
        guard commas.count == 1, let comma = commas.first,
              let position = significant.firstIndex(of: comma), position + 1 < significant.count,
              [")", "]"].contains(node.children[significant[position + 1]].text)
        else { return nil }
        return comma
    }
}
