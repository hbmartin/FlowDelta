import Foundation
import SwiftTreeSitter
import TreeSitterSwift

extension MemberImports {
    struct SwiftAlias: Sendable {
        let name: String
        let target: String?
    }

    static func aliases(in text: String) -> [SwiftAlias] {
        guard text.contains("typealias") else { return [] }
        let parser = Parser()
        guard (try? parser.setLanguage(Language(language: tree_sitter_swift()))) != nil,
              let root = parser.parse(text)?.rootNode
        else { return [] }
        return aliases(in: text, from: root)
    }

    static func aliases(in text: String, from root: Node) -> [SwiftAlias] {
        guard text.contains("typealias") else { return [] }
        let source = text as NSString
        var aliases: [SwiftAlias] = []
        var pending = [root]
        while let node = pending.popLast() {
            if node.nodeType == "typealias_declaration",
               let name = node.child(byFieldName: "name"), !name.isMissing,
               let value = node.child(byFieldName: "value"), !value.isMissing
            {
                let spelling = MemberReferences.identifier(source.substring(with: name.range))
                if MemberReferences.isIdentifier(spelling) {
                    aliases.append(SwiftAlias(name: spelling, target: aliasTarget(value, in: source)))
                }
            } else {
                pending += (0 ..< node.namedChildCount).reversed().compactMap { node.namedChild(at: $0) }
            }
        }
        return aliases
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
