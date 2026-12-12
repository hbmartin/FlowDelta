import FlowDeltaCore
import FlowDeltaParse

extension HeuristicConcernGrouper {
    /// A body's tokens in source order, outside its comments and the given ranges, and which of them are identifiers
    /// and type identifiers, from which `references(in:identifiers:typeIdentifiers:)` reads the names the body uses.
    /// A literal reads as an empty token, followed by each expression interpolated into it and an empty token after
    /// each one. An identifier that a declaration binds, or that names a type parameter in scope, is no identifier.
    ///
    /// The walk keeps its own stack, so that however deeply the body nests it never runs out of the thread's.
    struct BodyTokens {
        private(set) var tokens: [String] = []
        private(set) var identifiers: Set<Int> = []
        private(set) var typeIdentifiers: Set<Int> = []
        private let language: SourceLanguage
        private let profile: LanguageProfile

        init(body: SyntaxNode, language: SourceLanguage, skipping inner: [SourceRange], typeParameters: Set<String>?) {
            self.language = language
            profile = LanguageProfile.profile(for: language)
            let rules = profile.noise
            // The steps still to take, the next one last: what a step adds goes on in reverse, so that it comes off
            // in source order, before the steps that were already waiting.
            var pending: [BodyTokenStep] = [.node(body, parent: nil, bound: typeParameters)]
            while let step = pending.popLast() {
                guard case let .node(node, parent, bound) = step else {
                    tokens.append("")
                    continue
                }
                if rules.commentKinds.contains(node.kind)
                    || inner.contains(where: { $0.start <= node.range.start && node.range.end <= $0.end })
                {
                    continue
                }
                if rules.literalKinds.contains(node.kind) {
                    tokens.append("")
                    for expression in Self.interpolations(in: node, language: language).reversed() {
                        pending.append(.endOfInterpolation)
                        pending.append(.node(expression, parent: node, bound: bound))
                    }
                } else if node.children.isEmpty {
                    read(leaf: node, parent: parent, bound: bound)
                } else {
                    let enclosing = bound.map { $0.union(TypeParameterScope.parameters(of: node, language: language)) }
                    for child in node.children.reversed() {
                        let scope = enclosing.map {
                            TypeParameterScope.parameters(for: child, in: node, inheriting: $0, language: language)
                        }
                        pending.append(.node(child, parent: node, bound: scope))
                    }
                }
            }
        }

        private mutating func read(leaf node: SyntaxNode, parent: SyntaxNode?, bound: Set<String>?) {
            let bindingName = parent.map { Self.isBinding(node, in: $0, language: language) } == true
            let isTypeReference = Self.isTypeReference(node, language: language)
            if node.isNamed, isTypeReference, !bindingName, bound?.contains(node.text) == false {
                typeIdentifiers.insert(tokens.count)
                identifiers.insert(tokens.count)
            } else if node.isNamed, !isTypeReference, profile.identifierKinds.contains(node.kind), !bindingName,
                      language == .typescript || bound?.contains(node.text) != true
            {
                identifiers.insert(tokens.count)
            }
            tokens.append(node.text)
        }

        private static func isBinding(_ node: SyntaxNode, in parent: SyntaxNode, language: SourceLanguage) -> Bool {
            if TypeParameterScope.isBinding(node, in: parent, language: language) {
                return true
            }
            return node.fieldName == "name" && (parent.kind.hasSuffix("_declaration") ||
                parent.kind.hasSuffix("_definition") || parent.kind == "variable_declarator" ||
                parent.kind == "type_spec" || parent.kind == "type_alias"
                || language == .rust && parent.kind.hasSuffix("_item"))
        }

        private static func isTypeReference(_ node: SyntaxNode, language: SourceLanguage) -> Bool {
            switch language {
            case .swift: node.kind == "type_identifier" || node.kind == "user_type"
            case .typescript, .go, .rust: node.kind == "type_identifier"
            case .javascript, .python: false
            }
        }

        private static func interpolations(in node: SyntaxNode, language: SourceLanguage) -> [SyntaxNode] {
            switch language {
            case .javascript, .typescript:
                node.children.filter { $0.kind == "template_substitution" }
            case .swift:
                node.children.filter { $0.fieldName == "interpolation" || $0.kind == "interpolated_expression" }
            case .python where node.kind == "concatenated_string":
                node.children.filter { $0.kind == "string" }
            case .python:
                node.children.filter { $0.kind == "interpolation" }.flatMap(pythonInterpolationExpressions)
            case .go, .rust:
                []
            }
        }

        /// The expressions of a Python f-string interpolation in source order: its own, then those of each format
        /// specifier nested in it, such as `w` in `{x:{w}}`, each with the ones nested in it.
        private static func pythonInterpolationExpressions(_ interpolation: SyntaxNode) -> [SyntaxNode] {
            var expressions: [SyntaxNode] = []
            var pending = [interpolation]
            while let node = pending.popLast() {
                expressions += node.children.filter { $0.fieldName == "expression" }
                let format = node.firstChild(fieldName: "format_specifier")
                pending += (format?.children.filter { $0.kind == "format_expression" } ?? []).reversed()
            }
            return expressions
        }
    }
}

/// A step of the walk that reads a body's tokens: a node to read, with its parent and the type parameters in scope
/// there (nil when the caller tracks none), or the empty token that ends an interpolated expression.
private enum BodyTokenStep {
    case node(SyntaxNode, parent: SyntaxNode?, bound: Set<String>?)
    case endOfInterpolation
}
