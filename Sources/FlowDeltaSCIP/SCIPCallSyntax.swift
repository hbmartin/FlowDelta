import FlowDeltaCore
import FlowDeltaParse
import Foundation

struct SCIPCallSyntax {
    struct Site {
        let range: Range<Int>
        let spelling: String
        let name: String
        let qualifier: [String]
        var goPackage: String?
        var rustAbsolute = false

        func names(_ symbol: SCIPSymbol) -> Bool {
            guard let indexed = symbol.name, name == RustModules.identifier(indexed) else { return false }
            let namespaces = symbol.descriptors.filter { $0.suffix == .namespace }.map(\.name)
            if let goPackage {
                return namespaces.last == goPackage
            }
            guard !qualifier.isEmpty else { return true }
            let types = symbol.descriptors.dropLast().filter { $0.suffix == .type || $0.suffix == .typeParameter }
                .map { RustModules.typeStem($0.name) }.filter { $0 != "impl" }
            let owner = qualifier.map(RustModules.typeStem)
            let syntheticRoot = namespaces.first == "lib" || namespaces.first == "main"
            let path = Array(namespaces.dropFirst(syntheticRoot ? 1 : 0)) + types
            if !rustAbsolute, path.suffix(owner.count).elementsEqual(owner) {
                return true
            }
            // Rust Analyzer uses the defining crate for standard-library re-exports.
            if let first = owner.first, first == symbol.package.dropFirst().first
                || ["std", "core", "alloc"].contains(first) && symbol.package
                .contains(where: { ["std", "core", "alloc"].contains($0) })
            {
                return path.suffix(owner.count - 1).elementsEqual(owner.dropFirst())
            }
            return false
        }
    }

    let sites: [Range<Int>: Site]
    let opaqueRustNames: [Int: String]

    /// The languages whose parsed callees an index's references are matched against.
    private static let languages: Set<SourceLanguage> = [.go, .rust]

    /// Whether calls are read from the document at `path`: only Go and Rust syntax gives the per-site evidence that
    /// confirming or replacing an edge needs.
    static func supports(path: String) -> Bool {
        SourceLanguage(path: path).map(languages.contains) ?? false
    }

    init(source: String, path: String) throws {
        guard let language = SourceLanguage(path: path), Self.languages.contains(language) else {
            sites = [:]
            opaqueRustNames = [:]
            return
        }
        let snapshot = SourceSnapshot(
            path: path,
            revision: RevisionIdentity("scip-target"),
            language: language,
            text: source
        )
        let tree: SyntaxTree
        do {
            tree = try SourceSyntaxParser().parse(snapshot)
        } catch is SourceSyntaxParserError {
            sites = [:]
            opaqueRustNames = [:]
            return
        }
        let goImports = language == .go ? Self.goImports(in: tree.root) : [:]
        let rustFacts = snapshot.rustFacts
        var pending: [(SyntaxNode, [String])] = [(tree.root, [])]
        var result: [Range<Int>: Site] = [:]
        var opaque: [Int: String] = [:]
        while let (node, module) = pending.popLast() {
            try Task.checkCancellation()
            if language == .rust, node.kind == "token_tree" {
                for token in node.descendants where token.kind == "identifier" {
                    opaque[token.range.start.utf16Offset] = RustModules.identifier(token.text)
                }
                continue
            }
            let callee: SyntaxNode? = switch node.kind {
            case "call_expression": node.firstChild(fieldName: "function")
            // Go's grammar also parses generic calls with one argument as conversions. SCIP's method
            // descriptor distinguishes the function from a type at the same syntactic position.
            case "type_conversion_expression" where language == .go:
                node.firstChild(fieldName: "type").flatMap {
                    $0.kind == "generic_type" ? $0.firstChild(fieldName: "type") : nil
                }
            default: nil
            }
            if let callee,
               let site = Self.site(
                   for: callee,
                   language: language,
                   module: module,
                   goImports: goImports,
                   rustFacts: rustFacts
               )
            {
                result[site.range] = site
            }
            let inline = node.kind == "mod_item" ? node.firstChild(fieldName: "name")
                .map { RustModules.identifier($0.text) } : nil
            pending.append(contentsOf: node.children.reversed().map { child in
                (child, inline.map { module + [$0] } ?? module)
            })
        }
        sites = result
        opaqueRustNames = opaque
    }

    private static func site(
        for callee: SyntaxNode,
        language: SourceLanguage,
        module: [String],
        goImports: [String: String],
        rustFacts: RustModules.FileFacts?
    ) -> Site? {
        var target = callee
        while true {
            let inner: SyntaxNode? = switch target.kind {
            case "generic_function": target.firstChild(fieldName: "function")
            case "index_expression" where language == .go: target.firstChild(fieldName: "operand")
            case "parenthesized_expression": target.children.first { $0.isNamed && $0.kind != "comment" }
            default: nil
            }
            guard let inner else { break }
            target = inner
        }
        return language == .go ? goSite(target, imports: goImports) : rustSite(
            target,
            module: module,
            facts: rustFacts
        )
    }

    private static func goSite(_ target: SyntaxNode, imports goImports: [String: String]) -> Site? {
        switch target.kind {
        case "identifier", "type_identifier":
            return Site(range: target.range.utf16Range, spelling: target.text, name: target.text, qualifier: [])
        case "selector_expression":
            guard let name = target.firstChild(fieldName: "field") else { return nil }
            return Site(
                range: name.range.utf16Range,
                spelling: name.text,
                name: name.text,
                qualifier: [],
                goPackage: target.firstChild(fieldName: "operand").flatMap { goImports[$0.text] }
            )
        case "qualified_type":
            guard let name = target.firstChild(fieldName: "name") else { return nil }
            return Site(
                range: name.range.utf16Range,
                spelling: name.text,
                name: name.text,
                qualifier: [],
                goPackage: target.firstChild(fieldName: "package").flatMap { goImports[$0.text] }
            )
        default:
            return nil
        }
    }

    private static func rustSite(
        _ target: SyntaxNode,
        module: [String],
        facts: RustModules.FileFacts?
    ) -> Site? {
        switch target.kind {
        case "field_expression":
            guard let name = target.firstChild(fieldName: "field"), name.kind == "field_identifier" else { return nil }
            let normalized = RustModules.identifier(name.text)
            return Site(range: name.range.utf16Range, spelling: normalized, name: normalized, qualifier: [])
        case "identifier", "scoped_identifier":
            let name = target.firstChild(fieldName: "name") ?? target
            let visible = (facts?.imports ?? []).filter {
                $0.module == module && ($0.scope?.contains(name.range.start.utf16Offset) ?? true)
            }
            let segments = RustModules.pathSegments(target.text)
            guard let expansion = RustModules.expandImports(
                segments,
                imports: visible,
                absolute: target.text.hasPrefix("::"),
                qualifier: segments.count > 1,
                localModule: { facts?.declaredModules.contains(module + [$0]) == true }
            ),
                let actual = expansion.path.last
            else { return nil }
            let path = expansion.path
            var qualifier = Array(path.dropLast())
            if ["crate", "self", "super", "Self"].contains(qualifier.first ?? "") {
                qualifier.removeFirst()
            }
            return Site(
                range: name.range.utf16Range,
                spelling: RustModules.identifier(name.text),
                name: actual,
                qualifier: qualifier,
                rustAbsolute: expansion.absolute
            )
        default:
            return nil
        }
    }

    private static func goImports(in root: SyntaxNode) -> [String: String] {
        var imports: [String: String] = [:]
        for spec in root.descendants where spec.kind == "import_spec" {
            guard let literal = spec.firstChild(fieldName: "path"), literal.text.count >= 2 else { continue }
            let path = String(literal.text.dropFirst().dropLast())
            let components = path.split(separator: "/")
            guard let tail = components.last else { continue }
            let version = tail.first == "v" && tail.count > 1 && tail.dropFirst().allSatisfy(\.isNumber)
            let local = spec.firstChild(fieldName: "name")?
                .text ?? String(version ? components.dropLast().last ?? tail : tail)
            imports[local] = path
        }
        return imports
    }
}
