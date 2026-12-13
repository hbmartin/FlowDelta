import FlowDeltaCore
import Foundation
#if canImport(OSLog)
    import OSLog
#endif

public struct SourceEntityExtractor: Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "Triage")

    public init() {}

    public func entities(in tree: SyntaxTree) -> [SourceEntity] {
        if tree.snapshot.language == .swift {
            return SwiftEntityExtractor().entities(in: tree)
        }
        var result: [SourceEntity] = []
        visit(tree.root, language: tree.snapshot.language, path: tree.snapshot.path, result: &result)
        let sorted = result.sorted {
            ($0.path, $0.range.start, $0.qualifiedName) < ($1.path, $1.range.start, $1.qualifiedName)
        }
        Self.logger.debug(
            "Extracted \(sorted.count) \(tree.snapshot.language.displayName, privacy: .public) entities from \(tree.snapshot.path, privacy: .public)"
        )
        return sorted
    }

    /// Appends the entities declared at and below `root` in preorder, without recursion, so that no nesting can
    /// overflow the thread's stack.
    private func visit(_ root: SyntaxNode, language: SourceLanguage, path: String, result: inout [SourceEntity]) {
        // The items of Rust `impl` and `trait` bodies, which are methods and associated items.
        var typeMembers: Set<StableID> = []
        var rustImpls: [String: RustImplScope] = [:]
        DeclarationScopeWalk.walk(root) { node, containers, insideCallable in
            if language == .rust {
                Self.recordRustTypeMembers(of: node, into: &typeMembers)
                if let impl = Self.rustImplScope(of: node) {
                    let key = "impl " + node.id.rawValue
                    rustImpls[key] = impl
                    return (containers + [key], insideCallable)
                }
                if let name = Self.rustInlineScope(of: node) {
                    return (containers + [name], insideCallable)
                }
            }
            guard let declaration = declaration(
                for: node,
                language: language,
                containers: containers,
                insideCallable: insideCallable,
                isTypeMember: typeMembers.contains(node.id),
                rustImpls: rustImpls,
                path: path
            ) else {
                return (containers, insideCallable)
            }
            result.append(declaration.entity)
            return (declaration.childContainers, insideCallable || declaration.callable)
        }
    }

    private func declaration(
        for node: SyntaxNode,
        language: SourceLanguage,
        containers: [String],
        insideCallable: Bool,
        isTypeMember: Bool,
        rustImpls: [String: RustImplScope],
        path: String
    ) -> (entity: SourceEntity, childContainers: [String], callable: Bool)? {
        let classification = language == .rust
            ? Self.classifyRust(node, insideCallable: insideCallable, isTypeMember: isTypeMember)
            : classify(node, language: language, containers: containers, insideCallable: insideCallable)
        guard let classification else { return nil }
        let nameNode = node.firstChild(fieldName: "name")
            ?? node.firstDescendant(kind: classification.identifierKind)
        let name = normalizedName(nameNode?.text) ?? classification.fallbackName
        let parameters = classification.callable ? parameterClause(in: node) : ""
        let receiver = language == .go && node.kind == "method_declaration"
            ? goReceiverType(in: node)
            : nil
        let qualifiers = language == .rust ? containers.map { Self.rustQualifier($0, impls: rustImpls) } : containers
        let qualifiedName = (qualifiers + (receiver.map { [$0] } ?? []) + [name + parameters])
            .joined(separator: ".")
        let directBody = node.firstChild(fieldName: "body")
        let valueBody = node.firstChild(fieldName: "value")?.firstChild(fieldName: "body")
        let body = directBody ?? valueBody ?? node
        let scriptMethod = MemberFamily(language) == .script && classification.kind == .method
        let lexicalMethod = scriptMethod && insideCallable
            && ["method_definition", "method_signature", "public_field_definition"].contains(node.kind)
        let entity = SourceEntity(
            id: StableID(
                namespace: "entity",
                components: [path, classification.kind.rawValue, qualifiedName, String(node.range.start.utf16Offset)]
            ),
            kind: classification.kind,
            name: name,
            qualifiedName: qualifiedName,
            path: path,
            range: node.range,
            body: body,
            parameterNames: classification.callable ? Self.parameterNames(in: node, language: language) : nil,
            resultNames: classification.callable ? Self.resultNames(in: node, language: language) : nil,
            declarationHeader: DeclarationHeader.tokens(
                of: node,
                name: nameNode,
                body: body,
                rules: LanguageProfile.profile(for: language).noise
            ),
            containerPath: language == .rust ? Self.rustContainerPath(containers, impls: rustImpls)
                : containers + (receiver.map { [Self.receiverTypeName($0)] } ?? []),
            scriptIsStatic: scriptMethod ? node.children.contains { !$0.isNamed && $0.kind == "static" } : nil,
            scriptLocalMethod: lexicalMethod ? true : nil
        )
        var childContainers = containers
        if classification.container {
            childContainers.append(name)
        }
        return (entity, childContainers, classification.callable)
    }

    private func classify(
        _ node: SyntaxNode,
        language: SourceLanguage,
        containers: [String],
        insideCallable: Bool
    ) -> DeclarationClassification? {
        switch language {
        case .swift:
            nil
        case .typescript, .javascript:
            classifyTypeScriptOrJavaScript(node, containers: containers, insideCallable: insideCallable)
        case .python:
            classifyPython(node, containers: containers)
        case .go:
            classifyGo(node, containers: containers, insideCallable: insideCallable)
        case .rust:
            Self.classifyRust(node, insideCallable: insideCallable, isTypeMember: false)
        }
    }

    private func classifyTypeScriptOrJavaScript(
        _ node: SyntaxNode,
        containers: [String],
        insideCallable: Bool
    ) -> DeclarationClassification? {
        switch node.kind {
        case "class_declaration", "abstract_class_declaration", "interface_declaration":
            return .type(identifier: "identifier")
        case "function_declaration", "generator_function_declaration":
            return .callable(kind: containers.isEmpty ? .function : .method, identifier: "identifier")
        case "method_definition", "method_signature":
            return .callable(kind: .method, identifier: "property_identifier")
        case "public_field_definition":
            return isFunctionValue(node)
                ? .callable(kind: .method, identifier: "property_identifier")
                : nil
        case "variable_declarator":
            if isFunctionValue(node) {
                return .callable(kind: containers.isEmpty ? .function : .method, identifier: "identifier")
            }
            return containers.isEmpty && !insideCallable ? .binding(identifier: "identifier") : nil
        default:
            return nil
        }
    }

    private func classifyPython(
        _ node: SyntaxNode,
        containers: [String]
    ) -> DeclarationClassification? {
        switch node.kind {
        case "class_definition":
            .type(identifier: "identifier")
        case "function_definition":
            .callable(kind: containers.isEmpty ? .function : .method, identifier: "identifier")
        default:
            nil
        }
    }

    private func classifyGo(
        _ node: SyntaxNode,
        containers: [String],
        insideCallable: Bool
    ) -> DeclarationClassification? {
        switch node.kind {
        case "function_declaration":
            .callable(kind: .function, identifier: "identifier")
        case "method_declaration":
            .callable(kind: .method, identifier: "field_identifier")
        case "type_spec":
            .type(identifier: "type_identifier")
        case "var_spec" where containers.isEmpty && !insideCallable,
             "const_spec" where containers.isEmpty && !insideCallable:
            .binding(identifier: "identifier")
        default:
            nil
        }
    }

    private func isFunctionValue(_ node: SyntaxNode) -> Bool {
        let kind = node.firstChild(fieldName: "value")?.kind
        return kind == "arrow_function" || kind == "function_expression"
    }

    private func parameterClause(in declaration: SyntaxNode) -> String {
        let parameter = declaration.firstChild(fieldName: "parameters")
            ?? declaration.children.first { $0.kind.contains("parameter") }
        guard let parameter else { return "()" }
        return parameter.text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
    }

    /// Receiver, parameter and named-result names for the languages whose data flow reads syntax.
    static func parameterNames(in declaration: SyntaxNode, language: SourceLanguage) -> [String]? {
        if language == .javascript || language == .typescript {
            let callable = declaration.firstChild(fieldName: "value") ?? declaration
            if let parameter = callable.firstChild(fieldName: "parameter") {
                return scriptParameterNames(parameter)
            }
            return callable.firstChild(fieldName: "parameters").map { $0.children.flatMap(scriptParameterNames) }
        }
        guard let rules = LanguageProfile.profile(for: language).binding else { return nil }
        let lists = ["receiver", "parameters", "result"].compactMap { declaration.firstChild(fieldName: $0) }
        var names: [String] = []
        for list in lists where list.kind.contains("parameter") {
            for parameter in list.children where parameter.isNamed && parameter.kind != "attribute_item" {
                names += rules.declaredNames(ofParameter: parameter)
            }
        }
        return names.filter { !rules.ignoredNames.contains($0) }
    }

    private static func scriptParameterNames(_ parameter: SyntaxNode) -> [String] {
        switch parameter.kind {
        case "identifier", "shorthand_property_identifier_pattern":
            [parameter.text]
        case "required_parameter", "optional_parameter":
            (parameter.firstChild(fieldName: "pattern") ?? parameter.firstChild(fieldName: "name"))
                .map(scriptParameterNames) ?? []
        case "assignment_pattern", "object_assignment_pattern":
            parameter.firstChild(fieldName: "left").map(scriptParameterNames) ?? []
        case "pair_pattern":
            parameter.firstChild(fieldName: "value").map(scriptParameterNames) ?? []
        case "rest_pattern", "object_pattern", "array_pattern":
            parameter.children.flatMap(scriptParameterNames)
        default:
            []
        }
    }

    /// Named results, which a bare `return` reads, for the languages whose data flow reads syntax.
    static func resultNames(in declaration: SyntaxNode, language: SourceLanguage) -> [String]? {
        guard let rules = LanguageProfile.profile(for: language).binding, !rules.bareReturnKinds.isEmpty,
              let list = declaration.firstChild(fieldName: "result"), list.kind.contains("parameter")
        else { return nil }
        let names = list.children.filter(\.isNamed).flatMap { rules.declaredNames(ofParameter: $0) }
            .filter { !rules.ignoredNames.contains($0) }
        return names.isEmpty ? nil : names
    }

    /// The receiver's type as written, such as `*Map[K, V]`, with each run of whitespace read as one space.
    private func goReceiverType(in declaration: SyntaxNode) -> String? {
        guard let receiver = declaration.firstChild(fieldName: "receiver") else { return nil }
        let type: Substring
        if let node = receiver.children.first(where: { $0.kind == "parameter_declaration" })?
            .firstChild(fieldName: "type")
        {
            type = Substring(node.text)
        } else {
            // The type follows the receiver's name, and its type arguments can hold spaces.
            let text = receiver.text
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            let bracket = text.firstIndex(of: "[") ?? text.endIndex
            guard let name = text[..<bracket].split(whereSeparator: \.isWhitespace).last else { return nil }
            type = name + text[bracket...]
        }
        return normalizedName(type.split(whereSeparator: \.isWhitespace).joined(separator: " "))
    }

    /// The type a Go receiver names, without its pointer and type arguments: `*List[T]` gives `List`, so a
    /// method keeps its container when its receiver becomes a pointer.
    private static func receiverTypeName(_ receiver: String) -> String {
        let type = receiver.drop { $0 == "*" || $0 == "(" }
        let name = type.firstIndex(of: "[").map { type[..<$0] } ?? type
        return name.isEmpty ? receiver : String(name)
    }

    private func normalizedName(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct DeclarationClassification {
    let kind: EntityKind
    let callable: Bool
    let container: Bool
    let identifierKind: String
    let fallbackName: String

    static func type(identifier: String) -> DeclarationClassification {
        DeclarationClassification(
            kind: .type,
            callable: false,
            container: true,
            identifierKind: identifier,
            fallbackName: "<anonymous type>"
        )
    }

    static func callable(kind: EntityKind, identifier: String) -> DeclarationClassification {
        DeclarationClassification(
            kind: kind,
            callable: true,
            container: false,
            identifierKind: identifier,
            fallbackName: "<anonymous function>"
        )
    }

    static func binding(identifier: String) -> DeclarationClassification {
        DeclarationClassification(
            kind: .topLevelBinding,
            callable: false,
            container: false,
            identifierKind: identifier,
            fallbackName: "<binding>"
        )
    }
}
