import FlowDeltaCore
import Foundation

public struct LanguageProfile: Hashable, Sendable {
    public let language: SourceLanguage
    public let statementContainers: Set<String>
    public let conditionKinds: Set<String>
    public let loopKinds: Set<String>
    public let switchKinds: Set<String>
    public let returnKinds: Set<String>
    public let throwKinds: Set<String>
    public let breakKinds: Set<String>
    public let continueKinds: Set<String>
    public let tryKinds: Set<String>
    public let catchKinds: Set<String>
    public let finallyKinds: Set<String>
    public let callKinds: Set<String>
    public let identifierKinds: Set<String>
    /// Wrapper kinds that conversion replaces by their children, as if the grammar kept them hidden, such as Go
    /// 0.25's `statement_list`, so downstream analysis sees the shapes it was written for.
    public private(set) var flattenedKinds: Set<String> = []

    /// The profile of `language`, built once per language and shared.
    public static func profile(for language: SourceLanguage) -> LanguageProfile {
        profiles[language] ?? makeProfile(for: language)
    }

    private static let profiles: [SourceLanguage: LanguageProfile] = Dictionary(
        uniqueKeysWithValues: SourceLanguage.allCases.map { ($0, makeProfile(for: $0)) }
    )

    private static func makeProfile(for language: SourceLanguage) -> LanguageProfile {
        switch language {
        case .swift:
            LanguageProfile(
                language: .swift,
                statementContainers: ["statements"],
                conditionKinds: ["if_statement", "guard_statement"],
                loopKinds: ["for_statement", "while_statement", "repeat_while_statement"],
                switchKinds: ["switch_statement"],
                returnKinds: ["control_transfer_statement"],
                throwKinds: ["control_transfer_statement"],
                breakKinds: ["control_transfer_statement"],
                continueKinds: ["control_transfer_statement"],
                tryKinds: ["do_statement"],
                catchKinds: ["catch_block"],
                finallyKinds: [],
                callKinds: ["call_expression"],
                identifierKinds: ["simple_identifier"]
            )
        case .typescript, .javascript:
            LanguageProfile(
                language: language,
                statementContainers: ["program", "statement_block"],
                conditionKinds: ["if_statement", "ternary_expression"],
                loopKinds: ["for_statement", "for_in_statement", "while_statement", "do_statement"],
                switchKinds: ["switch_statement"],
                returnKinds: ["return_statement"],
                throwKinds: ["throw_statement"],
                breakKinds: ["break_statement"],
                continueKinds: ["continue_statement"],
                tryKinds: ["try_statement"],
                catchKinds: ["catch_clause"],
                finallyKinds: ["finally_clause"],
                callKinds: ["call_expression", "new_expression"],
                identifierKinds: ["identifier", "property_identifier", "shorthand_property_identifier"]
            )
        case .python:
            LanguageProfile(
                language: .python,
                statementContainers: ["module", "block"],
                conditionKinds: ["if_statement", "elif_clause", "conditional_expression"],
                loopKinds: ["for_statement", "while_statement"],
                switchKinds: ["match_statement"],
                returnKinds: ["return_statement"],
                throwKinds: ["raise_statement"],
                breakKinds: ["break_statement"],
                continueKinds: ["continue_statement"],
                tryKinds: ["try_statement"],
                catchKinds: ["except_clause", "except_group_clause"],
                finallyKinds: ["finally_clause"],
                callKinds: ["call"],
                identifierKinds: ["identifier"]
            )
        case .go:
            LanguageProfile(
                language: .go,
                statementContainers: ["source_file", "block"],
                conditionKinds: ["if_statement"],
                loopKinds: ["for_statement"],
                switchKinds: ["expression_switch_statement", "type_switch_statement", "select_statement"],
                returnKinds: ["return_statement"],
                throwKinds: [],
                breakKinds: ["break_statement"],
                continueKinds: ["continue_statement"],
                tryKinds: [],
                catchKinds: [],
                finallyKinds: [],
                callKinds: ["call_expression"],
                identifierKinds: ["identifier", "field_identifier", "package_identifier"],
                flattenedKinds: ["statement_list"]
            )
        }
    }
}

package extension SyntaxNode {
    /// Direct header segments, split where a body interrupts the header (as in JavaScript's do/while).
    func flowLoopHeader(in profile: LanguageProfile) -> [[SyntaxNode]] {
        var segments: [[SyntaxNode]] = []
        var segment: [SyntaxNode] = []
        for child in children {
            if child.fieldName == "body" || child.fieldName == "alternative" || child.kind == "else_clause"
                || profile.statementContainers.contains(child.kind)
            {
                if !segment.isEmpty {
                    segments.append(segment)
                }
                segment = []
            } else if !profile.noise.commentKinds.contains(child.kind) {
                segment.append(child)
            }
        }
        if !segment.isEmpty {
            segments.append(segment)
        }
        return segments
    }

    /// Header text for source navigation and lexical analysis, with the original spacing inside each segment.
    func flowLoopHeaderSource(in profile: LanguageProfile) -> [(range: SourceRange, text: String)] {
        let offset = range.start.utf16Offset
        return flowLoopHeader(in: profile).compactMap { segment in
            guard let first = segment.first, let last = segment.last else { return nil }
            let range = SourceRange(start: first.range.start, end: last.range.end)
            return (range, text.utf16Substring(range.start.utf16Offset - offset ..< range.end.utf16Offset - offset))
        }
    }

    /// The dispatch syntax of a generic switch or match case, up to its direct colon.
    var flowCaseHeader: ArraySlice<SyntaxNode>? {
        flowCaseDelimiter.map { children[..<$0] }
    }

    /// Keeps the original spelling for the case node's label and its source navigation.
    var flowCaseSourceHeader: String {
        guard let delimiter = flowCaseDelimiter else { return text }
        let length = children[delimiter].range.start.utf8Offset - range.start.utf8Offset
        return String(bytes: text.utf8.prefix(max(0, length)), encoding: .utf8) ?? text
    }

    private var flowCaseDelimiter: Int? {
        switch kind {
        case "switch_case", "switch_default", "case_clause", "default_clause",
             "expression_case", "type_case", "communication_case", "default_case":
            children.firstIndex { !$0.isNamed && $0.kind == ":" }
        default:
            nil
        }
    }

    func flowCaseLabel(rules: LanguageNoiseRules) -> String {
        guard let header = flowCaseHeader else { return kind }
        func tokens(_ node: SyntaxNode) -> [String] {
            if rules.commentKinds.contains(node.kind) {
                return []
            }
            if rules.literalKinds.contains(node.kind) || node.children.isEmpty {
                return [node.text]
            }
            return node.children.flatMap(tokens)
        }
        let label = header.flatMap(tokens).filter { !$0.isEmpty }.joined(separator: " ")
        return label.count > 88 ? String(label.prefix(85)) + "…" : label
    }
}
