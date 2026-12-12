import FlowDeltaCore
import FlowDeltaParse

/// The syntax that a decision, case or catch node compares and reads: its construct's header, without its body.
///
/// **Contract.** `roots(of:language:)` returns direct children of the construct, in source order.
/// - A decision node (`.condition`) of an `if`, `guard`, `elif`, conditional expression or switch lists its
///   construct's roots and their descendants as its `syntaxIDs` (`syntaxIDs(of:in:language:)`: each root, then its
///   descendants, in pre-order), and nothing else; a case node (`.switchCase`) those of its case clause
///   (`switch_entry`, `switch_case`, `case_clause`, …); a catch node (`.catchBlock`) those of its catch clause
///   (`catch_block`, `catch_clause`, `except_clause`, …). The roots are the listed syntax whose parent is not listed
///   (`outermost(_:syntaxByID:parentByID:)`), and their parent is the construct.
/// - A loop's decision node lists only its loop statement, as it did before headers were recorded, so that it pairs
///   through the statement when its header is rewritten; readers take its header from `roots(of:language:)`.
/// - The node's ID is still derived as before, from its construct or, in the generic builder, from an `if` condition
///   or switch subject.
/// - Their `sourceRanges` are `ranges(of:in:)`, one range per run of adjacent roots, except that a generic loop
///   keeps the header ranges of `flowLoopHeaderSource`, which include its keywords.
///
/// A decision's header leaves out the keywords that introduce it (`if`, `elif`, `guard`, `while`, `for`, `do`,
/// `repeat`, `switch`, `match`, `select`, `loop`), a Rust loop's label, its bodies, everything after its first body
/// (such as Go's `else`), the punctuation that opens a body (`{`, Swift's `else`, Python's `:`, a do/while's closing
/// `;`), and comments; a header with nothing else keeps its keyword, as Go's `select`, a bare `switch` or `for` or
/// Rust's `loop` does, and such a decision is labeled by that keyword alone. A conditional expression's header is its
/// condition. A case or catch clause's
/// header keeps its keyword (`case`, `default`, `catch`, `except`) and ends at the colon or body; a Go `select`
/// case leaves out its send or receive, which is a node of its own.
package enum FlowHeaderSyntax {
    /// The direct children of `construct` that form its header, or none when it is not a construct with a header.
    package static func roots(of construct: SyntaxNode, language: SourceLanguage) -> [SyntaxNode] {
        let profile = LanguageProfile.profile(for: language)
        let kind = construct.kind
        if kind == "switch_entry" || construct.flowCaseHeader != nil || profile.catchKinds.contains(kind) {
            return clauseHeader(of: construct, profile: profile)
        }
        if expressionKinds.contains(kind) {
            return expressionCondition(of: construct).map { [$0] } ?? []
        }
        guard profile.conditionKinds.contains(kind) || profile.loopKinds.contains(kind)
            || profile.switchKinds.contains(kind)
        else { return [] }
        let header = decisionChildren(of: construct, profile: profile)
        var roots = header.filter { $0.isNamed || !introducingKeywords.contains($0.kind) }
        if let last = roots.last, !last.isNamed, last.kind == ":" || last.kind == ";" {
            roots.removeLast()
        }
        return roots.isEmpty ? Array(header.prefix(1)) : roots
    }

    /// The `syntaxIDs` of a node whose header is `roots`: each root followed by its descendants, in pre-order. A loop,
    /// or a construct without header roots, lists only itself.
    package static func syntaxIDs(
        of roots: [SyntaxNode],
        in construct: SyntaxNode,
        language: SourceLanguage
    ) -> [StableID] {
        if roots.isEmpty || LanguageProfile.profile(for: language).loopKinds.contains(construct.kind) {
            return [construct.id]
        }
        return roots.flatMap { $0.descendants.map(\.id) }
    }

    /// The header roots among a node's syntax: those whose parent the node does not list.
    package static func outermost(
        _ ids: [StableID],
        syntaxByID: [StableID: SyntaxNode],
        parentByID: [StableID: SyntaxNode]
    ) -> [SyntaxNode] {
        let listed = Set(ids)
        return ids.compactMap { id in
            guard let syntax = syntaxByID[id] else { return nil }
            return parentByID[id].map { listed.contains($0.id) } == true ? nil : syntax
        }
    }

    /// Whether `roots` is only the keyword of a construct whose header has nothing else.
    package static func isKeywordOnly(_ roots: [SyntaxNode]) -> Bool {
        roots.count == 1 && roots.allSatisfy { !$0.isNamed && introducingKeywords.contains($0.kind) }
    }

    /// One range per run of roots that are adjacent children of `construct`.
    package static func ranges(of roots: [SyntaxNode], in construct: SyntaxNode) -> [SourceRange] {
        var indexByID: [StableID: Int] = [:]
        for (index, child) in construct.children.enumerated() where indexByID[child.id] == nil {
            indexByID[child.id] = index
        }
        var ranges: [SourceRange] = []
        var previousIndex: Int?
        for root in roots {
            let index = indexByID[root.id]
            if let index, let previousIndex, index == previousIndex + 1, let last = ranges.last {
                ranges[ranges.count - 1] = SourceRange(start: last.start, end: root.range.end)
            } else {
                ranges.append(root.range)
            }
            previousIndex = index
        }
        return ranges
    }

    /// The header's source text from its first root to its last, with the original spelling.
    package static func text(of roots: [SyntaxNode], in construct: SyntaxNode) -> String {
        guard let first = roots.first, let last = roots.last else { return "" }
        let offset = construct.range.start.utf16Offset
        return construct.text.utf16Substring(
            first.range.start.utf16Offset - offset ..< last.range.end.utf16Offset - offset
        )
    }

    private static let expressionKinds: Set<String> = ["ternary_expression", "conditional_expression"]

    private static let introducingKeywords: Set<String> = [
        "if", "elif", "guard", "while", "for", "do", "repeat", "switch", "match", "select", "loop"
    ]

    private static let bodyFields: Set<String> = ["body", "consequence", "alternative"]

    /// A clause's children up to its colon or body.
    private static func clauseHeader(of clause: SyntaxNode, profile: LanguageProfile) -> [SyntaxNode] {
        if let header = clause.flowCaseHeader {
            // A Go `select` case's send or receive is a node of its own.
            return header.filter { !profile.noise.commentKinds.contains($0.kind) && $0.fieldName != "communication" }
        }
        let header = clause.children.prefix { child in
            !(!child.isNamed && (child.kind == ":" || child.kind == "{")) && !isBody(child, profile: profile)
        }
        return header.filter { !profile.noise.commentKinds.contains($0.kind) }
    }

    /// A decision's children that are neither a body nor after the brace that opens one.
    private static func decisionChildren(of construct: SyntaxNode, profile: LanguageProfile) -> [SyntaxNode] {
        let comments = profile.noise.commentKinds
        if construct.kind == "repeat_while_statement" {
            let closing = construct.children.lastIndex { !$0.isNamed && $0.kind == "}" }
            let start = closing.map { $0 + 1 } ?? construct.children.endIndex
            return construct.children[start...].filter { !comments.contains($0.kind) }
        }
        if construct.kind == "do_statement",
           let body = construct.children.firstIndex(where: { $0.fieldName == "body" })
        {
            // `do { … } while (condition)` is headed by what follows its body.
            return construct.children[(body + 1)...].filter { !comments.contains($0.kind) }
        }
        // The header ends where the first body begins, so an `else` after it is not part of it.
        let opening = construct.children.firstIndex { child in
            (!child.isNamed && child.kind == "{") || child.kind == "statements" || child.kind == "switch_body"
                || (profile.language == .swift && child.kind == "else") || isBody(child, profile: profile)
        }
        let header = construct.children[..<(opening ?? construct.children.endIndex)]
        return header.enumerated().filter { index, child in
            // A Rust loop's label, `'outer:`, is no part of its header.
            let previous = index > 0 ? header[header.startIndex + index - 1] : nil
            let isLabel = profile.labeledLoops
                && (child.kind == "label" || (!child.isNamed && child.kind == ":" && previous?.kind == "label"))
            return !comments.contains(child.kind) && !isLabel
        }.map(\.element)
    }

    private static func isBody(_ child: SyntaxNode, profile: LanguageProfile) -> Bool {
        bodyFields.contains(child.fieldName ?? "") || profile.statementContainers.contains(child.kind)
            || child.kind == "else_clause" || child.kind == "elif_clause"
    }

    /// The condition of `a ? b : c` or Python's `b if a else c`.
    private static func expressionCondition(of expression: SyntaxNode) -> SyntaxNode? {
        if let condition = expression.firstChild(fieldName: "condition") {
            return condition
        }
        guard let keyword = expression.children.firstIndex(where: { !$0.isNamed && $0.kind == "if" }),
              keyword + 1 < expression.children.count
        else { return nil }
        return expression.children[keyword + 1]
    }
}
