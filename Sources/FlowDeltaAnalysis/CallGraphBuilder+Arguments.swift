import FlowDeltaCore

/// The labels a Swift call passes its arguments with, which tell overloads apart.
struct CallLabels: Hashable, Sendable {
    /// Each argument's label in parentheses, or `_` for an unlabeled argument.
    var arguments: [String] = []
    /// One entry per trailing closure: nil for the first, which takes no label, and then each later one's label.
    var trailingClosures: [String?] = []

    /// Whether a callable with these parameters takes these arguments. Each argument in parentheses fills the next
    /// parameter with its label, past parameters that have a default value or are variadic, and a variadic parameter
    /// also takes the unlabeled arguments after it. Each trailing closure then fills a later parameter: the first
    /// one whatever that parameter's label, and each later one by its label. Every parameter left over has a default
    /// value or is variadic.
    ///
    /// It walks the parameters once, keeping how many arguments, parenthesized ones first and then trailing
    /// closures, the parameters so far can take, so it takes time proportional to the parameters times the
    /// arguments.
    func accepts(_ parameters: [CallParameter]) -> Bool {
        let count = arguments.count + trailingClosures.count
        // Whether the parameters so far can take exactly the first `n` arguments, by `n`.
        var takes = [Bool](repeating: false, count: count + 1)
        takes[0] = true
        for parameter in parameters {
            var next = [Bool](repeating: false, count: count + 1)
            for argument in takes.indices where takes[argument] {
                if parameter.isOptional {
                    next[argument] = true
                }
                if argument < count, fits(argument, parameter) {
                    next[end(of: argument, filling: parameter)] = true
                }
            }
            takes = next
        }
        return takes[count]
    }

    /// Where the arguments that a parameter takes from `argument` on end: after that argument, and for a variadic
    /// parameter after the unlabeled parenthesized arguments that follow it.
    private func end(of argument: Int, filling parameter: CallParameter) -> Int {
        var next = argument + 1
        while parameter.isVariadic, next < arguments.count, arguments[next] == "_" {
            next += 1
        }
        return next
    }

    /// Whether the call passes no trailing closure and labels some argument in parentheses by what the argument is,
    /// not by a label that the common calls of many types share, such as `to` in `move(to:)`
    /// (`CallResolver.isCommonCallLabel`).
    var namesSomeArgument: Bool {
        trailingClosures.isEmpty && arguments.contains { $0 != "_" && !CallResolver.isCommonCallLabel($0) }
    }

    private func fits(_ argument: Int, _ parameter: CallParameter) -> Bool {
        guard argument >= arguments.count else { return arguments[argument] == parameter.label }
        return trailingClosures[argument - arguments.count].map { $0 == parameter.label } ?? true
    }
}

/// How many arguments a Go or Rust call passes, which tells whether a function can take them.
struct CallArity: Hashable, Sendable {
    let count: Int
    /// Whether the last argument spreads a slice, as `xs...` does.
    let spreads: Bool
    /// Whether the only argument is a call, whose results may fill several parameters.
    let isOneCall: Bool

    /// Whether a function with this many parameters, the last of them variadic or not, takes these arguments.
    func fits(_ parameters: Int, isVariadic: Bool) -> Bool {
        if isOneCall {
            return parameters >= 1
        }
        if spreads {
            return isVariadic && count == parameters
        }
        return isVariadic ? count >= parameters - 1 : count == parameters
    }
}

/// One parameter of a Swift callable: its label, `_` for none, and whether a call may leave it out.
struct CallParameter: Hashable, Sendable {
    let label: String
    /// Whether the declaration gives the parameter a default value.
    var isDefaulted = false
    /// Whether the parameter is variadic, such as `_ values: Int...`, and so takes any number of arguments.
    var isVariadic = false

    var isOptional: Bool {
        isDefaulted || isVariadic
    }
}

/// What a callable's declaration says about the arguments a call can pass it.
enum CallParameters: Sendable {
    /// A Swift callable's parameters.
    case labeled([CallParameter])
    /// A Go function's parameter count, and whether its last parameter is variadic.
    case counted(Int, isVariadic: Bool)
    /// A Rust function's parameter count without its `self`, and whether it takes `self`: a method call such as
    /// `cart.total(x)` passes the others, and a path call such as `Cart::total(&cart, x)` passes `self` first.
    case receiverCounted(Int, takesReceiver: Bool)

    var takesRustReceiver: Bool {
        if case let .receiverCounted(_, takesReceiver) = self {
            return takesReceiver
        }
        return false
    }

    /// The parameters of a Swift or Go callable; nil in the other languages, whose defaults, keyword arguments and
    /// optional parameters let a call pass almost any arguments.
    init?(of entity: SourceEntity, language: SourceLanguage, rustSignature: RustModules.CallableSignature? = nil) {
        switch language {
        case .swift:
            let parameters = CallGraphBuilder.swiftParameters(
                ofQualifiedName: entity.qualifiedName,
                header: entity.declarationHeader
            )
            guard let parameters else { return nil }
            self = .labeled(parameters)
        case .go:
            guard let clause = CallGraphBuilder.parameterClause(ofQualifiedName: entity.qualifiedName)
            else { return nil }
            self = .counted(clause.count, isVariadic: clause.last?.contains("...") == true)
        case .rust:
            if let rustSignature {
                self = .receiverCounted(rustSignature.parameterCount, takesReceiver: rustSignature.takesReceiver)
                return
            }
            // A trait's type, such as `<Cart as Fn(u8)>`, can hold parentheses before the parameters.
            let name = entity.qualifiedName
            guard let start = name.range(of: entity.name + "(", options: .backwards)?.lowerBound,
                  let clause = CallGraphBuilder.parameterClause(ofQualifiedName: String(name[start...]))
            else { return nil }
            let parameters = clause.map(Self.rustParameterWithoutAttributes).filter { !$0.isEmpty }
            let takesReceiver = parameters.first.map(Self.isRustReceiver) ?? false
            self = .receiverCounted(parameters.count - (takesReceiver ? 1 : 0), takesReceiver: takesReceiver)
        case .typescript, .javascript, .python:
            return nil
        }
    }

    /// Whether a Rust parameter is the method's receiver: `self`, `mut self`, `&self`, `&'a mut self` or
    /// `self: Box<Self>`.
    private static func isRustReceiver(_ parameter: Substring) -> Bool {
        let words = parameter.split { $0 == " " || $0 == "&" || $0 == ":" }.filter { !$0.hasPrefix("'") && $0 != "mut" }
        return words.first == "self"
    }

    private static func rustParameterWithoutAttributes(_ parameter: Substring) -> Substring {
        var remainder = parameter.drop(while: \.isWhitespace)
        while remainder.hasPrefix("#[") {
            var depth = 0
            guard let end = remainder.indices.dropFirst().first(where: { index in
                switch remainder[index] {
                case "[": depth += 1
                case "]": depth -= 1
                default: break
                }
                return depth == 0
            }) else { return remainder }
            remainder = remainder[remainder.index(after: end)...].drop(while: \.isWhitespace)
        }
        return remainder
    }

    /// Whether the call passes exactly one argument in parentheses for each of these Swift parameters, in order, by
    /// its label, and labels at least one of them by what it is (`CallLabels.namesSomeArgument`).
    func names(_ site: CallSite) -> Bool {
        guard case let .labeled(parameters) = self, let labels = site.labels, labels.namesSomeArgument else {
            return false
        }
        return labels.arguments == parameters.map(\.label)
    }

    /// Whether the call can pass its arguments to a callable with these parameters. A call that says nothing of its
    /// arguments, as in Python, TypeScript and JavaScript, can.
    func admit(_ site: CallSite) -> Bool {
        switch self {
        case let .labeled(parameters):
            site.labels?.accepts(parameters) ?? true
        case let .counted(count, isVariadic):
            site.arity?.fits(count, isVariadic: isVariadic) ?? true
        case let .receiverCounted(count, takesReceiver):
            site.arity.map { $0.count == count + (takesReceiver && site.isRustPath ? 1 : 0) } ?? true
        }
    }
}

/// Declaration evidence for treating an extension method as a default implementation.
struct SwiftRequirementSignature: Equatable {
    let parameters: [String]
    let generics: [String]
    let resultAndEffects: [String]
    let isStatic: Bool

    init?(_ entity: SourceEntity, builtinVoid: Bool) {
        let header = Self.header(of: entity)
        guard let open = CallGraphBuilder.parameterClauseStart(in: header),
              let function = header[..<open].lastIndex(of: "func"),
              let clause = CallGraphBuilder.parameterClause(ofQualifiedName: entity.qualifiedName)
        else { return nil }
        var depth = 1
        var close = open + 1
        while close < header.count {
            if header[close] == "(" {
                depth += 1
            }
            if header[close] == ")" {
                depth -= 1
            }
            if depth == 0 {
                break
            }
            close += 1
        }
        guard close < header.count else { return nil }
        let genericTokens = Array(header[(function + 1) ..< open])
        let binders = Self.genericBinders(in: genericTokens)
        parameters = clause.compactMap { parameter in
            guard let colon = parameter.firstIndex(of: ":") else { return nil }
            let tail = parameter[parameter.index(after: colon)...]
            let type = tail[..<(tail.firstIndex(of: "=") ?? tail.endIndex)]
            guard !type.allSatisfy(\.isWhitespace) else { return nil }
            return CallGraphBuilder.label(of: parameter) + ":" + Self.canonicalType(type, binders: binders)
        }
        guard parameters.count == clause.count else { return nil }
        generics = Self.canonicalTokens(genericTokens[...], binders: binders)
        let suffix = header.dropFirst(close + 1)
        let constraints = Self.topLevelToken("where", in: suffix)
        let effectsAndResult = suffix[..<constraints]
        let resultArrow = Self.topLevelToken("->", in: effectsAndResult)
        // The unescaped clause introducer and leading function effects are syntax. Typed
        // throws still contains type references inside its parentheses.
        let effects = Self.canonicalTokens(effectsAndResult[..<resultArrow], binders: binders, inEffects: true)
        let result = Self.canonicalTokens(effectsAndResult[resultArrow...], binders: binders)
        let whereClause = suffix[constraints...]
        let requirements = Array(whereClause.prefix(1))
            + Self.canonicalTokens(whereClause.dropFirst(), binders: binders)
        resultAndEffects = Self.canonicalResult(effects + result + requirements, builtinVoid: builtinVoid)
        isStatic = header[..<function].contains("static") || header[..<function].contains("class")
    }

    private static func topLevelToken(_ token: String, in tokens: ArraySlice<String>) -> Int {
        var depth = 0
        for index in tokens.indices {
            let current = tokens[index]
            if depth == 0, current == token {
                return index
            }
            switch current {
            case "(", "[", "<": depth += 1
            case ")", "]", ">": depth -= 1
            default: break
            }
        }
        return tokens.endIndex
    }

    private static func genericBinders(in tokens: [String]) -> [String: String] {
        guard tokens.first == "<" else { return [:] }
        var depth = 0
        var beginsParameter = true
        var names: [String: String] = [:]
        for token in tokens {
            if token == "<" {
                depth += 1
            } else if token == ">" {
                depth -= 1
            } else if depth == 1 {
                if token == "," {
                    beginsParameter = true
                } else if beginsParameter, token != "each" {
                    names[identifierSpelling(token)] = "$" + String(names.count)
                    beginsParameter = false
                }
            }
        }
        return names
    }

    private static func canonicalType(_ type: Substring, binders: [String: String]) -> String {
        var tokens: [String] = []
        var identifier = ""
        for character in type {
            if character.isLetter || character.isNumber || character == "_" || character == "`" {
                identifier.append(character)
            } else {
                if !identifier.isEmpty {
                    tokens.append(identifier)
                    identifier.removeAll(keepingCapacity: true)
                }
                if character == ">", tokens.last == "-" {
                    tokens[tokens.count - 1] = "->"
                } else if !character.isWhitespace {
                    tokens.append(String(character))
                }
            }
        }
        if !identifier.isEmpty {
            tokens.append(identifier)
        }
        return canonicalTokens(tokens[...], binders: binders).joined(separator: " ")
    }

    /// Rename generic binders by position and remove escaping where it does not change the type syntax.
    private static func canonicalTokens(
        _ tokens: ArraySlice<String>, binders: [String: String], inEffects: Bool = false
    ) -> [String] {
        var scopes: [String] = []
        return tokens.indices.map { index in
            let raw = tokens[index]
            switch raw {
            case "(", "[", "<":
                scopes.append(raw)
            case ")" where scopes.last == "(", "]" where scopes.last == "[", ">" where scopes.last == "<":
                scopes.removeLast()
            default:
                break
            }
            let qualified = index > tokens.startIndex && tokens[index - 1] == "."
            let tupleLabel = scopes.last == "(" && index + 1 < tokens.endIndex && tokens[index + 1] == ":"
            if qualified || tupleLabel {
                return identifierSpelling(raw)
            }
            let token = canonicalIdentifier(raw)
            if inEffects, scopes.isEmpty {
                return token
            }
            return binders[identifierSpelling(raw)] ?? token
        }
    }

    private static func canonicalIdentifier(_ token: String) -> String {
        // These spellings are type syntax when unescaped, and identifiers when escaped.
        if ["`Any`", "`Self`", "`any`", "`some`"].contains(token) {
            return token
        }
        return identifierSpelling(token)
    }

    private static func identifierSpelling(_ token: String) -> String {
        guard token.first == "`", token.last == "`", token.count > 2 else { return token }
        return String(token.dropFirst().dropLast())
    }

    private static func canonicalResult(_ tokens: [String], builtinVoid: Bool) -> [String] {
        guard let arrow = tokens.firstIndex(of: "->") else { return tokens }
        let end = tokens[arrow...].firstIndex(of: "where") ?? tokens.endIndex
        let result = Array(tokens[(arrow + 1) ..< end])
        if builtinVoid && result == ["Void"] || result == ["Swift", ".", "Void"] || result == ["(", ")"] {
            return Array(tokens[..<arrow]) + Array(tokens[end...])
        }
        return tokens
    }

    private static func header(of entity: SourceEntity) -> [String] {
        if let header = entity.declarationHeader, !header.isEmpty {
            return header
        }
        // A requirement has no implementation body. Its declaration is stored as the body.
        let name = entity.body.firstChild(fieldName: "name")?.id
        func tokens(_ node: SyntaxNode) -> [String] {
            guard node.id != name, !node.kind.contains("comment") else { return [] }
            return node.children.isEmpty ? [node.text] : node.children.flatMap(tokens)
        }
        return tokens(entity.body)
    }
}

extension CallGraphBuilder {
    /// The parameter labels of a Swift callable's qualified name, such as `["_", "with"]` for
    /// `Frame.outer(_ value: Int,with handler: () -> Void)`: each parameter's first word, which is its label or
    /// `_`. Generic parameters, which the extractor lists as `<T>`, are no parameters. Nil without a parameter clause.
    static func parameterLabels(ofQualifiedName name: String) -> [String]? {
        parameterClause(ofQualifiedName: name)?.map(label(of:))
    }

    /// A Swift callable's parameters: their labels and variadics from its qualified name, and their default values
    /// from its declaration header. Nil without a parameter clause.
    static func swiftParameters(ofQualifiedName name: String, header: [String]?) -> [CallParameter]? {
        guard let clause = parameterClause(ofQualifiedName: name) else { return nil }
        let defaults = header.flatMap(defaultedParameters(inHeader:))
        let known = defaults?.count == clause.count ? defaults : nil
        return clause.enumerated().map { offset, parameter in
            CallParameter(
                label: label(of: parameter),
                isDefaulted: known?[offset] ?? false,
                isVariadic: parameter.hasSuffix("...")
            )
        }
    }

    /// The parameters in a qualified name's parameter clause, such as `_ value: Int` and `with handler: () -> Void`
    /// for `Frame.outer(_ value: Int,with handler: () -> Void)` or `a` and `b int` for Go's `F(a, b int)`, split at
    /// the clause's top-level commas. Generic parameters, which the Swift extractor lists as `<T>`, are no
    /// parameters. Nil without a parameter clause.
    static func parameterClause(ofQualifiedName name: String) -> [Substring]? {
        guard let open = name.firstIndex(of: "("), name.last == ")" else { return nil }
        let clause = name[name.index(after: open) ..< name.index(before: name.endIndex)]
        var parameters: [Substring] = []
        var depth = 0
        var start = clause.startIndex
        var previous: Character = " "
        for index in clause.indices {
            defer { previous = clause[index] }
            switch clause[index] {
            case "(", "[", "<", "{": depth += 1
            // The `>` of a function type's `->` closes nothing.
            case ">" where previous == "-": break
            case ")", "]", ">", "}": depth = max(depth - 1, 0)
            case "," where depth == 0:
                parameters.append(clause[start ..< index])
                start = clause.index(after: index)
            default: break
            }
        }
        parameters.append(clause[start...])
        return parameters.compactMap { parameter in
            let trimmed = parameter.drop { $0 == " " }
            return trimmed.isEmpty || trimmed.hasPrefix("<") ? nil : trimmed
        }
    }

    /// A Swift parameter's label: its first word, which is its label or `_`.
    static func label(of parameter: Substring) -> String {
        let label = parameter.prefix { $0 != ":" }.split(separator: " ").first.map(String.init) ?? "_"
        return MemberReferences.identifier(label)
    }

    /// Whether each parameter in a Swift declaration header's parameter clause has a default value (`= …`), or nil
    /// when the header has no clause. Brackets nest, and so do a type's generic `<…>`, but not the `<` and `>` of a
    /// default value such as `1 < 2`. A literal is one token, whatever commas it holds.
    static func defaultedParameters(inHeader tokens: [String]) -> [Bool]? {
        guard let open = parameterClauseStart(in: tokens) else { return nil }
        var defaults: [Bool] = []
        var depth = 0
        var isDefaulted = false
        var isEmpty = true
        for token in tokens[(open + 1)...] {
            switch token {
            case "(", "[", "{":
                depth += 1
            case "<" where !isDefaulted:
                depth += 1
            case ")" where depth == 0:
                return isEmpty ? defaults : defaults + [isDefaulted]
            case ")", "]", "}":
                depth = max(depth - 1, 0)
            case ">" where !isDefaulted:
                depth = max(depth - 1, 0)
            case "," where depth == 0:
                defaults.append(isDefaulted)
                isDefaulted = false
                isEmpty = true
                continue
            case "=" where depth == 0:
                isDefaulted = true
            default:
                break
            }
            isEmpty = false
        }
        return nil
    }

    /// The index of the `(` that opens a Swift header's parameter clause: the first one outside the attributes
    /// before it, such as `@available(macOS 10, *)`.
    fileprivate static func parameterClauseStart(in tokens: [String]) -> Int? {
        var index = 0
        while index < tokens.count {
            if tokens[index] == "(" {
                return index
            }
            guard tokens[index] == "@" else {
                index += 1
                continue
            }
            // Past the attribute's name, and then past its arguments.
            index += 2
            guard index < tokens.count, tokens[index] == "(" else { continue }
            var depth = 0
            repeat {
                depth += tokens[index] == "(" ? 1 : tokens[index] == ")" ? -1 : 0
                index += 1
            } while depth > 0 && index < tokens.count
        }
        return nil
    }
}
