/// A named receiver and the values its collection produces, when either can be read from local syntax.
struct ReceiverTypeHint: Hashable, Sendable {
    var type: String?
    var iteration: [String?]?
    var rustResult: RustResultType?
    var ambiguousRustResult = false
    /// Where a Rust type is spelled: the signature for a parameter's, or the statement of the body that spells it,
    /// as a `let`'s annotation or its value's constructor does. A binding that borrows or copies another keeps the
    /// other's. Nil where a function's result or a collection's element gives the type.
    var rustSpelledAt: RustBindingTypeSite?
    var scriptClass: ScriptLocalClassID?
    var scriptElementClass: ScriptLocalClassID?
    var pythonImport: PythonReceiverImport?

    static func read(_ tokens: [String], language: SourceLanguage) -> Self {
        switch language {
        case .go:
            go(tokens)
        case .python:
            python(tokens)
        case .typescript, .javascript:
            script(tokens)
        case .rust:
            rust(tokens)
        case .swift:
            Self(type: MemberReceiverBindings.typeName(Array(tokens.drop {
                $0 == ":" || $0 == "inout" || $0 == "any" || $0 == "some"
            })))
        }
    }

    private static func go(_ tokens: [String]) -> Self {
        let spelling = tokens.drop { $0 == "*" || $0 == "..." }
        if spelling.first == "[", let end = closing("]", after: spelling.startIndex, in: tokens) {
            return Self(iteration: [nil, MemberReceiverBindings.goNamedType(Array(tokens[(end + 1)...]))])
        }
        if spelling.first == "map", let open = spelling.firstIndex(of: "["),
           let end = closing("]", after: open, in: tokens)
        {
            let key = MemberReceiverBindings.goNamedType(Array(tokens[(open + 1) ..< end]))
            let value = MemberReceiverBindings.goNamedType(Array(tokens[(end + 1)...]))
            return Self(iteration: [key, value])
        }
        if let channel = spelling.firstIndex(of: "chan"), channel <= spelling.startIndex + 1 {
            let value = Array(spelling.dropFirst(channel - spelling.startIndex + 1).drop { $0 == "<-" })
            return Self(iteration: [MemberReceiverBindings.goNamedType(value)])
        }
        return Self(type: MemberReceiverBindings.goNamedType(tokens))
    }

    private static func python(_ tokens: [String]) -> Self {
        guard let open = tokens.firstIndex(of: "["), open > 0, tokens.last == "]" else {
            return Self(type: MemberReceiverBindings.typeName(tokens))
        }
        let collection = tokens[open - 1].lowercased()
        let arguments = split(Array(tokens[(open + 1) ..< (tokens.count - 1)]))
        let element = arguments.first.flatMap(MemberReceiverBindings.typeName)
        switch collection {
        case "list", "set", "frozenset", "sequence", "iterable", "iterator", "collection", "dict", "mapping":
            return Self(iteration: [element])
        case "tuple" where arguments.count == 2 && arguments[1] == ["..."]:
            return Self(iteration: [element])
        default:
            return Self()
        }
    }

    private static func script(_ tokens: [String]) -> Self {
        let spelling = Array(tokens.drop { $0 == ":" || $0 == "readonly" })
        if spelling.suffix(2) == ["[", "]"] {
            return Self(iteration: [MemberReceiverBindings.typeName(Array(spelling.dropLast(2)))])
        }
        if let open = spelling.firstIndex(of: "<"), open > 0, spelling.last == ">",
           ["Array", "ReadonlyArray", "Iterable", "Set"].contains(spelling[open - 1])
        {
            return Self(iteration: [MemberReceiverBindings
                    .typeName(Array(spelling[(open + 1) ..< (spelling.count - 1)]))])
        }
        return Self(type: MemberReceiverBindings.typeName(tokens))
    }

    static func goResults(of entity: SourceEntity) -> [Self] {
        guard entity.kind == .function, let header = entity.declarationHeader,
              let open = firstParameterList(in: header),
              let end = closing(")", after: open, in: header)
        else { return [] }
        let tail = Array(header[(end + 1)...].prefix { $0 != "{" })
        guard !tail.isEmpty else { return [] }
        guard tail.first == "(" else { return [go(tail)] }
        guard let close = closing(")", after: 0, in: tail) else { return [] }
        return goTuple(split(Array(tail[1 ..< close])))
    }

    private static func goTuple(_ clauses: [[String]]) -> [Self] {
        let isNamed = clauses.contains { clause in
            clause.count > 1 && MemberReferences.isIdentifier(clause[0]) && clause[1] != "."
                && clause[1] != "[" && clause[0] != "map" && clause[0] != "chan"
                && !["func", "interface", "struct"].contains(clause[0])
        } || clauses.contains { clause in
            clause.count > 2 && MemberReferences.isIdentifier(clause[0]) && clause[1 ..< 3].elementsEqual(["[", "]"])
        }
        guard isNamed else { return clauses.map(go) }
        var waiting = 0
        var results: [Self] = []
        for clause in clauses {
            waiting += 1
            if clause.count > 1 {
                results += Array(repeating: go(Array(clause.dropFirst())), count: waiting)
                waiting = 0
            }
        }
        return waiting == 0 ? results : []
    }

    private static func firstParameterList(in tokens: [String]) -> Int? {
        var brackets = 0
        for (index, token) in tokens.enumerated() {
            if token == "(", brackets == 0 {
                return index
            }
            if token == "[" {
                brackets += 1
            }
            if token == "]" {
                brackets -= 1
            }
        }
        return nil
    }

    private static func closing(_ closer: String, after start: Int, in tokens: [String]) -> Int? {
        let opener = tokens[start]
        var depth = 0
        for index in tokens.indices.dropFirst(start) {
            if tokens[index] == opener {
                depth += 1
            }
            if tokens[index] == closer {
                depth -= 1
            }
            if depth == 0 {
                return index
            }
        }
        return nil
    }

    private static func split(_ tokens: [String]) -> [[String]] {
        var pieces: [[String]] = []
        var piece: [String] = []
        var depth = 0
        for token in tokens {
            if token == ",", depth == 0 {
                pieces.append(piece)
                piece = []
            } else {
                piece.append(token)
            }
            if ["(", "[", "<", "{"].contains(token) {
                depth += 1
            }
            if [")", "]", ">", "}"].contains(token) {
                depth -= 1
            }
        }
        if !piece.isEmpty {
            pieces.append(piece)
        }
        return pieces
    }
}
