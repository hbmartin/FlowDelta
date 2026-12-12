extension MemberReceiverBindings {
    /// Binds the names a Rust `let`, `if let`, `while let`, `for` or `match` arm pattern declares, from the end of
    /// the binding to the end of its scope. A `let` with a type, or with a value whose type its syntax spells, such
    /// as `Cart::new()`, `Cart { … }`, `Cart(…)` or a call to a function the analyzed files declare a result for,
    /// gives its name that type; a `for` over a typed collection gives the element type; any other name only
    /// shadows outer ones.
    static func collectRust(
        _ node: SyntaxNode, in range: Range<Int>, typeNames: MemberTypeNames, into bindings: inout [String: [Binding]]
    ) {
        switch node.kind {
        case "let_declaration":
            guard let pattern = node.firstChild(fieldName: "pattern") else { return }
            let declared = node.firstChild(fieldName: "type")
            let hint: ReceiverTypeHint = if let declared {
                ReceiverTypeHint.read(MemberDeclarations.leaves(of: declared).map(\.text), language: .rust)
            } else if let value = node.firstChild(fieldName: "value") {
                rustInitializerType(value, typeNames: typeNames, bindings: bindings)
            } else {
                ReceiverTypeHint()
            }
            bindRustPattern(pattern, hint: hint, explicit: declared != nil, in: range, into: &bindings)
        case "let_condition":
            guard let pattern = node.firstChild(fieldName: "pattern") else { return }
            bindRustPattern(pattern, hint: ReceiverTypeHint(), explicit: false, in: range, into: &bindings)
        case "for_expression":
            guard let pattern = node.firstChild(fieldName: "pattern"), let body = node.firstChild(fieldName: "body")
            else { return }
            let source = node.firstChild(fieldName: "value")
                .map { rustInitializerType($0, typeNames: typeNames, bindings: bindings) }
            let element = source?.iteration.flatMap { $0.count == 1 ? $0[0] : nil }
            let scope = body.range.start.utf16Offset ..< body.range.end.utf16Offset
            bindRustPattern(pattern, hint: ReceiverTypeHint(type: element), explicit: false, in: scope, into: &bindings)
        case "match_arm":
            guard let pattern = node.firstChild(fieldName: "pattern") else { return }
            let scope = pattern.range.end.utf16Offset ..< node.range.end.utf16Offset
            bindRustPattern(pattern, hint: ReceiverTypeHint(), explicit: false, in: scope, into: &bindings)
        default:
            return
        }
    }

    /// Binds each name a pattern declares: the whole hint for a bare name, nothing typed for a name inside a
    /// destructuring pattern. A capitalized bare name, such as `None`, is a constant or a variant, never a binding.
    private static func bindRustPattern(
        _ pattern: SyntaxNode,
        hint: ReceiverTypeHint,
        explicit: Bool,
        in range: Range<Int>,
        into bindings: inout [String: [Binding]]
    ) {
        let bare = pattern.kind == "identifier" ? pattern
            : pattern.kind == "mut_pattern" || pattern.kind == "ref_pattern"
            ? pattern.children.first { $0.kind == "identifier" } : nil
        if let bare {
            guard bare.text.first?.isUppercase != true else { return }
            let known = explicit || hint.type != nil || hint.iteration != nil
            addBinding(bare.text, hint: hint, evidence: known ? .known : .weak, in: range, into: &bindings)
            return
        }
        for name in rustPatternNames(pattern) {
            addBinding(name, hint: ReceiverTypeHint(), evidence: .weak, in: range, into: &bindings)
        }
    }

    /// The names a destructuring pattern binds, in source order: identifiers that are not a path, a type, a
    /// struct pattern's field name, or a capitalized constant or variant, and each shorthand field.
    static func rustPatternNames(_ pattern: SyntaxNode) -> [String] {
        var names: [String] = []
        var pending = [pattern]
        while let node = pending.popLast() {
            switch node.kind {
            case "identifier":
                if node.fieldName != "type", node.fieldName != "name", node.text.first?.isUppercase != true {
                    names.append(node.text)
                }
            case "shorthand_field_identifier":
                names.append(node.text)
            case "scoped_identifier", "scoped_type_identifier", "type_identifier", "generic_type":
                continue
            default:
                pending.append(contentsOf: node.children.filter(\.isNamed).reversed())
            }
        }
        return names
    }

    /// The type a Rust expression's syntax spells: `Type::new(…)` and the other constructors by convention, a
    /// struct expression `Type { … }`, a tuple struct `Type(…)`, a reference `&x` to a typed value, a typed local,
    /// or a call to a function whose analyzed declarations all return one type.
    private static func rustInitializerType(
        _ expression: SyntaxNode, typeNames: MemberTypeNames, bindings: [String: [Binding]]
    ) -> ReceiverTypeHint {
        var value = expression
        while ["reference_expression", "parenthesized_expression", "try_expression"].contains(value.kind),
              let inner = value.firstChild(fieldName: "value") ?? value.children.first(where: \.isNamed)
        {
            value = inner
        }
        switch value.kind {
        case "struct_expression":
            return ReceiverTypeHint(type: value.firstChild(fieldName: "name").flatMap(rustTypeName(of:)))
        case "identifier":
            return visibleBinding(value.text, at: value, in: bindings)?.hint ?? ReceiverTypeHint()
        case "call_expression":
            return rustCallResultType(value, typeNames: typeNames, bindings: bindings)
        default:
            return ReceiverTypeHint()
        }
    }

    /// The type a Rust call's syntax spells: a constructor by convention, a tuple struct, a function's declared
    /// result, or the collection an iteration adapter such as `v.iter()` iterates.
    private static func rustCallResultType(
        _ call: SyntaxNode, typeNames: MemberTypeNames, bindings: [String: [Binding]]
    ) -> ReceiverTypeHint {
        guard var callee = call.firstChild(fieldName: "function") else { return ReceiverTypeHint() }
        if callee.kind == "generic_function", let function = callee.firstChild(fieldName: "function") {
            callee = function
        }
        switch callee.kind {
        case "identifier" where callee.text.first?.isUppercase == true:
            return ReceiverTypeHint(type: callee.text)
        case "identifier" where visibleBinding(callee.text, at: callee, in: bindings) == nil:
            return ReceiverTypeHint(type: typeNames.result(of: callee.text, family: .rust))
        case "scoped_identifier":
            guard let path = callee.firstChild(fieldName: "path"), let name = callee.firstChild(fieldName: "name"),
                  let owner = rustTypeName(of: path)
            else { return ReceiverTypeHint() }
            if MemberReader.isRustConstructorName(name.text) {
                return ReceiverTypeHint(type: owner)
            }
            let result = typeNames.result(of: name.text, family: .rust)
            return ReceiverTypeHint(type: result == "Self" ? owner : result)
        case "field_expression":
            // `v.iter()` and its kin iterate what `v` holds, so `for x in v.iter()` reads as `for x in v`.
            guard let field = callee.firstChild(fieldName: "field"), rustIterationAdapters.contains(field.text),
                  let receiver = callee.firstChild(fieldName: "value")
            else { return ReceiverTypeHint() }
            let hint = rustInitializerType(receiver, typeNames: typeNames, bindings: bindings)
            return hint.iteration == nil ? ReceiverTypeHint() : hint
        default:
            return ReceiverTypeHint()
        }
    }

    private static let rustIterationAdapters: Set<String> = ["drain", "into_iter", "iter", "iter_mut"]

    /// The name of the type a path or type node names, by its last segment, such as `Cart` for `crate::cart::Cart`
    /// or `Cart<T>`; nil for a lowercase segment, which names a module or a function, and for `Self`.
    static func rustTypeName(of node: SyntaxNode) -> String? {
        var current = node
        while true {
            switch current.kind {
            case "generic_type", "generic_type_with_turbofish":
                guard let type = current.firstChild(fieldName: "type") else { return nil }
                current = type
            case "scoped_identifier", "scoped_type_identifier":
                guard let name = current.firstChild(fieldName: "name") else { return nil }
                current = name
            case "identifier", "type_identifier":
                let text = current.text
                return text.first?.isUppercase == true && text != "Self" ? text : nil
            default:
                return nil
            }
        }
    }
}

extension ReceiverTypeHint {
    /// A Rust type spelling: references, `mut`, lifetimes, `dyn` and `impl` drop away, a smart pointer such as
    /// `Box<T>` gives `T`, a collection such as `Vec<T>`, `[T]` or `HashSet<T>` iterates `T`, and a path gives its last
    /// segment.
    static func rust(_ tokens: [String]) -> Self {
        var spelling = Array(tokens.drop {
            $0 == ":" || $0 == "&" || $0 == "&&" || $0 == "mut" || $0 == "dyn" || $0 == "impl" || $0.hasPrefix("'")
        })
        if spelling.first == "[", let end = spelling.lastIndex(of: "]") {
            let element = Array(spelling[1 ..< end].prefix { $0 != ";" })
            return Self(iteration: [rust(element).type])
        }
        while let open = spelling.firstIndex(of: "<"), open > 0, spelling.last == ">" {
            let head = spelling[open - 1]
            let argument = Array(spelling[(open + 1) ..< (spelling.count - 1)])
            if rustPointers.contains(head) {
                spelling = Array(argument.drop { $0 == "dyn" || $0 == "mut" || $0.hasPrefix("'") })
                continue
            }
            if rustSequences.contains(head) {
                return Self(iteration: [rust(argument).type])
            }
            spelling = Array(spelling[..<open])
        }
        guard let last = spelling.last, spelling.count == 1 || spelling.dropLast().last == "::",
              last.first?.isUppercase == true, last != "Self", MemberReferences.isIdentifier(last)
        else { return Self() }
        return Self(type: last)
    }

    private static let rustPointers: Set<String> = ["Arc", "Box", "Cell", "Cow", "Mutex", "Rc", "RefCell", "RwLock"]
    private static let rustSequences: Set<String> = [
        "BTreeSet", "BinaryHeap", "HashSet", "IndexSet", "LinkedList", "Vec", "VecDeque"
    ]
}
