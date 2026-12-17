extension MemberReceiverBindings {
    /// Binds the names a Rust `let`, `if let`, `while let`, `for` or `match` arm pattern declares, from the end of
    /// the binding to the end of its scope. A `let` with a type, or with a value whose type its syntax spells, such
    /// as `Cart::new()`, `Cart { … }`, `Cart(…)` or a call to a function the analyzed files declare a result for,
    /// gives its name that type; a `for` over a typed collection gives the element type; any other name only
    /// shadows outer ones. `module` is the module the body is in, which `crate::`, `self::` and `super::` paths
    /// start from.
    static func collectRust(
        _ node: SyntaxNode,
        in range: Range<Int>,
        successEnd: Int?,
        typeNames: MemberTypeNames,
        module: [String],
        file: String,
        into bindings: inout [String: [Binding]]
    ) {
        switch node.kind {
        case "let_declaration":
            guard let pattern = node.firstChild(fieldName: "pattern") else { return }
            let declared = node.firstChild(fieldName: "type")
            let value = node.firstChild(fieldName: "value")
            let hint: ReceiverTypeHint = if let declared {
                ReceiverTypeHint.read(MemberDeclarations.leaves(of: declared).map(\.text), language: .rust)
                    .spelled(at: declared)
            } else if let value {
                rustInitializerType(value, typeNames: typeNames, module: module, file: file, bindings: bindings)
            } else {
                ReceiverTypeHint()
            }
            bindRustPattern(
                pattern,
                hint: hint,
                explicit: declared != nil || value.map(Self.isRustCrateQualifiedCall) == true,
                allowUppercase: true,
                in: range,
                into: &bindings
            )
        case "let_condition":
            guard let pattern = node.firstChild(fieldName: "pattern"), let successEnd else { return }
            let scope = range.lowerBound ..< max(range.lowerBound, successEnd)
            bindRustPattern(pattern, hint: ReceiverTypeHint(), explicit: false, in: scope, into: &bindings)
        case "for_expression":
            guard let pattern = node.firstChild(fieldName: "pattern"), let body = node.firstChild(fieldName: "body")
            else { return }
            let source = node.firstChild(fieldName: "value")
                .map { rustInitializerType($0, typeNames: typeNames, module: module, file: file, bindings: bindings) }
            let element = source?.iteration.flatMap { $0.count == 1 ? $0[0] : nil }
            let scope = body.range.start.utf16Offset ..< body.range.end.utf16Offset
            bindRustPattern(pattern, hint: ReceiverTypeHint(type: element), explicit: false, in: scope, into: &bindings)
        case "match_arm":
            guard let pattern = node.firstChild(fieldName: "pattern") else { return }
            let start = pattern.firstChild(fieldName: "condition")?.range.start ?? pattern.range.end
            let scope = start.utf16Offset ..< node.range.end.utf16Offset
            bindRustPattern(pattern, hint: ReceiverTypeHint(), explicit: false, in: scope, into: &bindings)
        default:
            return
        }
    }

    /// An explicit module-qualified call with an unknown result gives no basis for a member-name hint.
    private static func isRustCrateQualifiedCall(_ value: SyntaxNode) -> Bool {
        guard value.kind == "call_expression",
              var callee = value.firstChild(fieldName: "function") else { return false }
        if callee.kind == "generic_function", let function = callee.firstChild(fieldName: "function") {
            callee = function
        }
        guard callee.kind == "scoped_identifier", let path = callee.firstChild(fieldName: "path") else { return false }
        return path.text.hasPrefix("::") || RustModules.pathSegments(path.text).first
            .map { ["crate", "self", "super"].contains($0) } == true
    }

    /// Binds each name a pattern declares: the whole hint for a bare name, nothing typed for a name inside a
    /// destructuring pattern. A capitalized bare name, such as `None`, is a constant or a variant, never a binding.
    private static func bindRustPattern(
        _ pattern: SyntaxNode,
        hint: ReceiverTypeHint,
        explicit: Bool,
        allowUppercase: Bool = false,
        in range: Range<Int>,
        into bindings: inout [String: [Binding]]
    ) {
        let bare = pattern.kind == "identifier" ? pattern
            : pattern.kind == "mut_pattern" || pattern.kind == "ref_pattern"
            ? pattern.children.first { $0.kind == "identifier" } : nil
        if let bare {
            guard allowUppercase || pattern.kind != "identifier" || bare.text.first?.isUppercase != true else { return }
            let known = explicit || hint.type != nil || hint.iteration != nil || hint.rustResult != nil
                || hint.ambiguousRustResult
            addBinding(
                RustModules.identifier(bare.text),
                hint: hint,
                evidence: known ? .known : .weak,
                in: range,
                into: &bindings
            )
            return
        }
        for name in rustPatternNames(pattern) {
            addBinding(
                RustModules.identifier(name),
                hint: ReceiverTypeHint(),
                evidence: .weak,
                in: range,
                into: &bindings
            )
        }
    }

    /// The names a destructuring pattern binds, in source order: identifiers that are not a path, a type, a
    /// struct pattern's field name, or a capitalized constant or variant, and each shorthand field.
    static func rustPatternNames(_ pattern: SyntaxNode) -> [String] {
        var names: [String] = []
        var pending = [pattern]
        while let node = pending.popLast() {
            if node.fieldName == "condition" {
                continue
            }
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
        _ expression: SyntaxNode,
        typeNames: MemberTypeNames,
        module: [String],
        file: String,
        bindings: [String: [Binding]]
    ) -> ReceiverTypeHint {
        var value = expression
        while ["parenthesized_expression", "try_expression"].contains(value.kind),
              let inner = value.firstChild(fieldName: "value") ?? value.children.first(where: \.isNamed)
        {
            value = inner
        }
        switch value.kind {
        case "reference_expression":
            guard let operand = value.firstChild(fieldName: "value") else { return ReceiverTypeHint() }
            let mutable = value.children.contains { $0.kind == "mutable_specifier" }
            var hint = rustInitializerType(
                operand, typeNames: typeNames, module: module, file: file, bindings: bindings
            )
            hint.type = hint.type.map { (mutable ? "&mut " : "&") + $0 }
            hint.rustResult?.borrowedIndirections.insert(mutable ? "&mut" : "&", at: 0)
            return hint
        case "struct_expression":
            return ReceiverTypeHint(type: value.firstChild(fieldName: "name").flatMap(rustTypeName(of:)))
                .spelled(at: value)
        case "identifier":
            return visibleBinding(value.text, at: value, in: bindings)?.hint ?? ReceiverTypeHint()
        case "call_expression":
            return rustCallResultType(value, typeNames: typeNames, module: module, file: file, bindings: bindings)
        default:
            return ReceiverTypeHint()
        }
    }

    /// The type a Rust call's syntax spells: a constructor by convention, a tuple struct, a function's declared
    /// result, or the collection an iteration adapter such as `v.iter()` iterates.
    private static func rustCallResultType(
        _ call: SyntaxNode, typeNames: MemberTypeNames, module: [String], file: String, bindings: [String: [Binding]]
    ) -> ReceiverTypeHint {
        guard var callee = call.firstChild(fieldName: "function") else { return ReceiverTypeHint() }
        if callee.kind == "generic_function", let function = callee.firstChild(fieldName: "function") {
            callee = function
        }
        switch callee.kind {
        case "identifier" where callee.text.first?.isUppercase == true:
            return ReceiverTypeHint(type: callee.text).spelled(at: callee)
        case "identifier" where visibleBinding(callee.text, at: callee, in: bindings) == nil:
            return ReceiverTypeHint(type: typeNames.result(of: callee.text, family: .rust))
        case "scoped_identifier":
            guard let path = callee.firstChild(fieldName: "path"), let name = callee.firstChild(fieldName: "name")
            else { return ReceiverTypeHint() }
            let owner = rustTypeName(of: path) == nil ? nil : path.text
            if let result = typeNames.rustResult(
                of: name.text, through: path.text, in: module, file: file, at: name.range.start.utf16Offset
            ) {
                return ReceiverTypeHint(rustResult: result, ambiguousRustResult: result == nil)
            }
            return ReceiverTypeHint(type: MemberReader.isRustConstructorName(name.text) ? owner : nil).spelled(at: path)
        case "field_expression":
            // `v.iter()` and its kin iterate what `v` holds, so `for x in v.iter()` reads as `for x in v`.
            guard let field = callee.firstChild(fieldName: "field"), rustIterationAdapters.contains(field.text),
                  let receiver = callee.firstChild(fieldName: "value")
            else { return ReceiverTypeHint() }
            let hint = rustInitializerType(
                receiver,
                typeNames: typeNames,
                module: module,
                file: file,
                bindings: bindings
            )
            return hint.iteration == nil ? ReceiverTypeHint() : hint
        default:
            return ReceiverTypeHint()
        }
    }

    private static let rustIterationAdapters: Set<String> = ["drain", "into_iter", "iter", "iter_mut"]

    /// The name of the type a path or type node names, by its last segment, such as `Cart` for `crate::cart::Cart`
    /// or `Cart<T>`; nil for a lowercase segment, which names a module or a function, and for `Self`.
    static func rustTypeName(of node: SyntaxNode) -> String? {
        let path = RustModules.pathSegments(node.text)
        guard let type = path.last, RustModules.typeStem(type).first?.isUppercase == true, type != "Self" else {
            return nil
        }
        return node.text.hasPrefix("::") ? "::" + path.joined(separator: "::") : path.joined(separator: "::")
    }
}

/// Where a Rust binding's type is written.
package enum RustBindingTypeSite: Hashable, Sendable {
    /// The signature of the callable that declares the binding as a parameter.
    case signature
    /// The statement of the body, at this offset, that spells the type.
    case body(Int)
}

package extension MemberReceiverBindings {
    /// Where the Rust binding that `name` reads at `offset` has its type written: the signature for a parameter, or
    /// the statement that spells it, as a `let`'s annotation or its value's constructor does, and for a binding that
    /// borrows or copies another, as `let y = &x` does, wherever the other's is. A closure's annotated parameter
    /// reads as the signature's. It is nil for a type that a function's result or a collection's element gives,
    /// which is written elsewhere, and for a name that nothing in the body binds.
    func rustTypeSite(of name: String, at offset: Int) -> RustBindingTypeSite? {
        guard let binding = binding(named: name, at: offset), binding.type != nil else { return nil }
        return binding.hint.rustSpelledAt ?? (binding.evidence == .annotated ? .signature : nil)
    }
}

extension ReceiverTypeHint {
    /// The hint with its type spelled where `node` starts (`rustSpelledAt`).
    func spelled(at node: SyntaxNode) -> Self {
        var hint = self
        hint.rustSpelledAt = type == nil ? nil : .body(node.range.start.utf16Offset)
        return hint
    }

    /// The hint of a Rust parameter, whose type its callable's signature spells (`rustSpelledAt`).
    func spelledInSignature() -> Self {
        var hint = self
        hint.rustSpelledAt = type == nil ? nil : .signature
        return hint
    }

    /// A Rust type spelling preserves references for lookup. A smart pointer such as
    /// `Box<T>` gives `T`, a collection such as `Vec<T>`, `[T]` or `HashSet<T>` iterates `T`, and a path gives its last
    /// segment.
    static func rust(_ tokens: [String]) -> Self {
        let indirections = RustModules.receiverIndirections(tokens.joined(separator: " "))
        var start = tokens.startIndex
        while start + 1 < tokens.endIndex, ["&", "&&"].contains(tokens[start]), tokens[start + 1] == "'" {
            guard start + 2 < tokens.endIndex else { return Self() }
            start += 3
        }
        var spelling = Array(tokens[start...].drop {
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
            break
        }
        let path = RustModules.pathSegments(spelling.joined(separator: " "))
        guard let last = path.last, last != "Self", MemberReferences.isIdentifier(RustModules.typeStem(last))
        else { return Self() }
        let prefix = indirections.map { $0 == "&" ? $0 : $0 + " " }.joined()
        let absolute = spelling.first == "::" ? "::" : ""
        return Self(type: prefix + absolute + path.joined(separator: "::"))
    }

    private static let rustPointers: Set<String> = ["Arc", "Box", "Cell", "Cow", "Mutex", "Rc", "RefCell", "RwLock"]
    private static let rustSequences: Set<String> = [
        "BTreeSet", "BinaryHeap", "HashSet", "IndexSet", "LinkedList", "Vec", "VecDeque"
    ]
}
