import FlowDeltaCore
import Foundation

/// Rust items: functions, and methods inside `impl` and `trait` bodies; structs, enums, unions and traits as types;
/// module-level `const` and `static` items as bindings. An `impl` block and an inline `mod` are scopes but not
/// entities: an `impl Cart` names its items `Cart.…`, an `impl Display for Cart` names them `<Cart as Display>.…`
/// so that two traits' methods of one name stay apart, and both keep `Cart` as their container. A `mod tests`
/// qualifies the names of its items, `tests.…`, but is no container: a function in it is still free.
extension SourceEntityExtractor {
    static func classifyRust(
        _ node: SyntaxNode, insideCallable: Bool, isTypeMember: Bool
    ) -> DeclarationClassification? {
        switch node.kind {
        case "function_item":
            .callable(kind: isTypeMember ? .method : .function, identifier: "identifier")
        case "function_signature_item" where isTypeMember:
            .callable(kind: .method, identifier: "identifier")
        case "struct_item", "enum_item", "union_item", "trait_item":
            .type(identifier: "type_identifier")
        case "const_item" where !insideCallable, "static_item" where !insideCallable && !isTypeMember:
            .binding(identifier: "identifier")
        default:
            nil
        }
    }

    /// Records the items declared directly in an `impl` or `trait` body as its members.
    static func recordRustTypeMembers(of node: SyntaxNode, into members: inout Set<StableID>) {
        guard node.kind == "impl_item" || node.kind == "trait_item",
              let body = node.firstChild(fieldName: "body")
        else { return }
        for child in body.children where child.isNamed {
            members.insert(child.id)
        }
    }

    struct RustImplScope {
        let owner: String
        let qualifier: String
    }

    static func rustImplScope(of node: SyntaxNode) -> RustImplScope? {
        guard node.kind == "impl_item", let type = node.firstChild(fieldName: "type") else { return nil }
        let parameters = Set(node.firstChild(fieldName: "type_parameters")?.children.compactMap {
            $0.firstChild(fieldName: "name")?.text
        } ?? [])
        let elidable = rustElidableLifetimes(of: node, parameters: parameters)
        var nominal = type
        var omitted: Set<StableID> = []
        while ["reference_type", "pointer_type"].contains(nominal.kind),
              let inner = nominal.firstChild(fieldName: "type")
        {
            omitted.formUnion(nominal.children.filter { $0.kind == "lifetime" && elidable.contains($0.text) }.map(\.id))
            nominal = inner
        }
        let generic = nominal.firstChild(fieldName: "type_arguments")
        let arguments = generic?.children.filter { $0.isNamed && !$0.kind.hasSuffix("comment") } ?? []
        if let generic, !arguments.isEmpty, arguments.allSatisfy({ parameters.contains($0.text) }) {
            omitted.insert(generic.id)
        }
        let owner = rustSpelling(of: type, omitting: omitted)
        let outer = rustOuterSpelling(of: type, omitting: omitted)
        let qualifier = node.firstChild(fieldName: "trait").map { "<\(outer) as \(rustSpelling(of: $0))>" } ?? outer
        return RustImplScope(owner: owner, qualifier: qualifier)
    }

    /// Eliding a singly used, unconstrained life parameter preserves the impl's applicability.
    private static func rustElidableLifetimes(of node: SyntaxNode, parameters: Set<String>) -> Set<String> {
        let lifetimes = parameters.filter { $0.hasPrefix("'") && $0 != "'static" }
        guard !lifetimes.isEmpty else { return ["'_"] }
        var pending = node.children.filter { $0.fieldName != "body" && $0.fieldName != "type_parameters" }
        var uses: [String: Int] = [:]
        for parameter in node.firstChild(fieldName: "type_parameters")?.children ?? [] {
            if let bounds = parameter.firstChild(fieldName: "bounds") {
                pending.append(bounds)
                if let name = parameter.firstChild(fieldName: "name") {
                    uses[name.text, default: 0] += 1
                }
            }
        }
        while let part = pending.popLast() {
            if part.kind == "lifetime" {
                uses[part.text, default: 0] += 1
            } else {
                pending.append(contentsOf: part.children)
            }
        }
        return lifetimes.filter { uses[$0] == 1 }.union(["'_"])
    }

    static func rustInlineScope(of node: SyntaxNode) -> String? {
        guard node.kind == "mod_item", node.firstChild(fieldName: "body") != nil,
              let name = node.firstChild(fieldName: "name")
        else { return nil }
        return moduleMarker + name.text
    }

    /// Select the outer name from its syntax, before rendering const arguments or reference qualifiers.
    private static func rustOuterSpelling(of type: SyntaxNode, omitting omitted: Set<StableID>) -> String {
        var outer = type
        while ["generic_type", "reference_type", "pointer_type"].contains(outer.kind),
              let inner = outer.firstChild(fieldName: "type")
        {
            outer = inner
        }
        return rustSpelling(
            of: type, shortening: outer.kind == "scoped_type_identifier" ? outer.id : nil, omitting: omitted
        )
    }

    /// Marks a module among the containers, which a name can never start with.
    private static let moduleMarker = "mod "

    /// A type's tokens as written, with a space only between two adjacent words, so that `Box< dyn  Shape >` reads
    /// `Box<dyn Shape>` and `Pair<u8 , u16>` reads `Pair<u8,u16>`, however the source is formatted. Comments drop.
    static func rustSpelling(
        of type: SyntaxNode, shortening outer: StableID? = nil, omitting omitted: Set<StableID> = []
    ) -> String {
        var spelling = ""
        var pending = [type]
        while let node = pending.popLast() {
            guard !omitted.contains(node.id) else { continue }
            if node.id == outer, let name = node.firstChild(fieldName: "name") {
                pending.append(name)
                continue
            }
            guard !node.kind.hasSuffix("comment") else { continue }
            let literal = ["string_literal", "raw_string_literal", "char_literal"].contains(node.kind)
            guard literal || node.children.isEmpty else {
                pending.append(contentsOf: node.children.reversed())
                continue
            }
            let token = literal ? node.text : node.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let last = spelling.last, let first = token.first, isWordCharacter(last), isWordCharacter(first) {
                spelling.append(" ")
            }
            spelling += token
        }
        return spelling
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character == "_" || character.isLetter || character.isNumber
    }

    static func rustQualifier(_ container: String, impls: [String: RustImplScope]) -> String {
        if let scope = impls[container] {
            return scope.qualifier
        }
        return container.hasPrefix(moduleMarker) ? String(container.dropFirst(moduleMarker.count)) : container
    }

    static func rustContainerPath(_ containers: [String], impls: [String: RustImplScope]) -> [String] {
        containers.filter { !$0.hasPrefix(moduleMarker) }.map { impls[$0]?.owner ?? $0 }
    }
}
