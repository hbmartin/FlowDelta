import Foundation
import SwiftTreeSitter
import TreeSitterSwift

extension MemberImports {
    struct SwiftAlias: Sendable {
        let name: String
        let target: String?
    }

    static func aliases(in text: String) -> [SwiftAlias] {
        guard text.contains("typealias"), let root = swiftRoot(for: text) else { return [] }
        return aliases(in: text, from: root)
    }

    /// The aliases in source order, or none for a tree with more than `nodeLimit` nodes, as for a file too large to
    /// analyze.
    ///
    /// A tree cursor steps to a sibling in constant time, while indexing a child scans its earlier siblings, which
    /// is quadratic in the flat child lists that error recovery can leave.
    static func aliases(
        in text: String,
        from root: Node,
        nodeLimit: Int = AnalysisLimits.default.maximumSyntaxNodesPerFile
    ) -> [SwiftAlias] {
        guard text.contains("typealias") else { return [] }
        let source = text as NSString
        var aliases: [SwiftAlias] = []
        let cursor = root.treeCursor
        var visited = 0
        while true {
            visited += 1
            guard visited <= nodeLimit else { return [] }
            var alias: SwiftAlias?
            if let node = cursor.currentNode, node.isNamed {
                alias = switch node.nodeType {
                case "typealias_declaration": swiftAlias(from: node, in: source)
                case "ERROR": recoverSwiftAlias(from: node, in: source)
                default: nil
                }
            }
            if let alias {
                aliases.append(alias)
            } else if cursor.goToFirstChild() {
                continue
            }
            // The cursor cannot leave the subtree of the node it started at.
            while !cursor.gotoNextSibling() {
                guard cursor.gotoParent() else { return aliases }
            }
        }
    }

    static func swiftRoot(for text: String) -> Node? {
        let parser = Parser()
        guard (try? parser.setLanguage(Language(language: tree_sitter_swift()))) != nil else { return nil }
        return parser.parse(text)?.rootNode
    }

    private static func swiftAlias(from node: Node, in source: NSString) -> SwiftAlias? {
        guard let name = node.child(byFieldName: "name"), !name.isMissing,
              let value = node.child(byFieldName: "value"), !value.isMissing
        else { return nil }
        let spelling = MemberReferences.identifier(source.substring(with: name.range))
        guard MemberReferences.isIdentifier(spelling) else { return nil }
        return SwiftAlias(name: spelling, target: aliasTarget(value, in: source))
    }

    /// The grammar sometimes emits a valid same-line alias as an error sibling after a semicolon.
    private static func recoverSwiftAlias(from node: Node, in source: NSString) -> SwiftAlias? {
        guard node.firstChild?.nodeType == "typealias",
              let preceding = node.previousSibling
        else { return nil }
        let end = NSMaxRange(preceding.range)
        let start = node.range.location
        guard end <= start else { return nil }
        let gap = source.substring(with: NSRange(location: end, length: start - end))
        guard gap.trimmingCharacters(in: .whitespaces) == ";" else { return nil }

        let fragment = source.substring(with: node.range)
        guard let root = swiftRoot(for: fragment), !root.hasError else { return nil }
        let declarations = (0 ..< root.namedChildCount).compactMap { root.namedChild(at: $0) }.filter {
            $0.nodeType != "comment" && $0.nodeType != "multiline_comment"
        }
        guard declarations.count == 1, let declaration = declarations.first,
              declaration.nodeType == "typealias_declaration"
        else { return nil }
        return swiftAlias(from: declaration, in: fragment as NSString)
    }

    private static func aliasTarget(_ value: Node, in source: NSString) -> String? {
        switch value.nodeType {
        case "type_identifier":
            let name = MemberReferences.identifier(source.substring(with: value.range))
            return MemberReferences.isIdentifier(name) ? name : nil
        case "user_type":
            let names = (0 ..< value.namedChildCount).compactMap { index -> String? in
                guard let part = value.namedChild(at: index), part.nodeType == "type_identifier" else { return nil }
                return aliasTarget(part, in: source)
            }
            return names.isEmpty ? nil : names.joined(separator: ".")
        default:
            return nil
        }
    }
}
