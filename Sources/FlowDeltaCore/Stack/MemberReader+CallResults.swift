extension MemberReader {
    /// The type of the call that ends at `close`: a constructor such as `Canvas()` or `new Canvas()`, or a callable
    /// whose every declaration in the analyzed files returns the same type name.
    ///
    /// It scans back to the matching `(`, so the work is the call's length.
    func callResult(
        endingAt close: Int, in tokens: [SyntaxNode], context: Context, followLocalMethod: Bool = true
    ) -> MemberReceiver {
        if context.family == .rust, let call = context.rustCalls[tokens[close].range.end.utf16Offset] {
            return rustAssociatedCallResult(call, context: context)
        }
        guard let index = Self.callOpening(endingAt: close, in: tokens), index > 0, tokens[index - 1].isNamed
        else { return .opaque }
        let family = context.family
        let token = tokens[index - 1]
        let callee = token.text
        if family == .script || family == .python {
            let rooted = Self.dottedRoot(endingAt: index - 1, in: tokens)
            let start = rooted ?? Self.dottedStart(endingAt: index - 1, in: tokens)
            let root = tokens[start]
            let name = tokens[start ..< index].map(\.text).joined()
            let offset = root.range.start.utf16Offset
            let local = context.bindings.binding(named: root.text, at: offset)
            if family == .script, start > 0, tokens[start - 1].kind == "new" {
                if let binding = local {
                    return start == index - 1
                        ? binding.scriptClassDeclaration.map { .scriptLocalClass($0, isStatic: false) } ?? .opaque
                        : .opaque
                }
                return .scriptType(name, isStatic: false)
            }
            if family == .python, rooted == index - 1, let local, let result = local.pythonCallResult {
                return local.pythonCallAwaits ? .opaque : Self.pythonReceiver(result)
            }
            if family == .python, rooted == nil {
                return followLocalMethod
                    ? localPythonMethodReceiver(callee, preceding: index, in: tokens, context: context) ?? .opaque
                    : .opaque
            }
            if family == .python,
               let binding = local ?? context.pythonNamespace.binding(root.text, at: offset),
               binding.pythonImport != nil || binding.pythonModuleClass != nil || callee.first?.isUppercase == true
            {
                return Self.pythonReceiver(PythonReceiverFlow.constructor(name) { _ in binding })
            }
            // A module function bound to a bare name, such as a `def Widget` after `from models import Widget`, is
            // called, so its result is its annotation's and never the type its name spells.
            if family == .python, rooted == index - 1, local == nil,
               let callable = context.pythonNamespace.callable(named: callee, at: offset)
            {
                return callable.kind.exposesResult(awaited: false)
                    ? callable.annotatedResult.map(Self.pythonReceiver) ?? .opaque : .opaque
            }
        }
        if family == .swift, let type = typeNames.aliases[callee] {
            return .type(type)
        }
        if family == .rust, index >= 3, tokens[index - 2].text == "::" {
            return Self.rustTokenOwner(endingAt: index - 3, in: tokens).map { owner in
                rustAssociatedCallResult(.init(
                    name: callee, owner: owner, offset: token.range.start.utf16Offset
                ), context: context)
            } ?? .opaque
        }
        if typeNames.declared[family]?.contains(callee) == true || family != .go && callee.first?.isUppercase == true {
            return family == .script ? .scriptType(callee, isStatic: false) : .type(callee)
        }
        return typeNames.result(of: callee, family: family).map {
            family == .script ? .scriptType($0, isStatic: false) : .type($0)
        } ?? .opaque
    }

    private static func pythonReceiver(_ hint: ReceiverTypeHint) -> MemberReceiver {
        hint.pythonImport.map(MemberReceiver.pythonImportedType) ?? hint.type.map(MemberReceiver.type) ?? .opaque
    }

    private static func callOpening(endingAt close: Int, in tokens: [SyntaxNode]) -> Int? {
        var depth = 0
        for index in stride(from: close, through: 0, by: -1) {
            let token = tokens[index]
            if token.text == ")", !token.isNamed {
                depth += 1
            } else if opensParenthesis(token) {
                depth -= 1
                if depth == 0 {
                    return index
                }
            }
        }
        return nil
    }

    private func localPythonMethodReceiver(
        _ name: String, preceding index: Int, in tokens: [SyntaxNode], context: Context
    ) -> MemberReceiver? {
        guard index > 3, tokens[index - 2].text == ".", tokens[index - 3].text == ")" else { return nil }
        let receiver = callResult(endingAt: index - 3, in: tokens, context: context, followLocalMethod: false)
        let declaration: PythonModuleClass
        let type: [String]
        switch receiver {
        case let .pythonImportedType(imported):
            switch imported.origin {
            case let .localClass(local) where ExactPath.isSame(local.path, as: context.path):
                declaration = local
                type = imported.typePath
            case .module, .alternatives:
                // The member index resolves another module's class, and the method that class or a base declares.
                return .pythonImportedType(PythonReceiverImport(resultOf: name, on: imported))
            case .localClass, .methodResult:
                return nil
            }
        case let .type(name):
            type = name.split(separator: ".").map(String.init)
            let matches = entities.filter { $0.kind == .type && ExactPath.isSame($0.path, as: context.path)
                && MemberIndex.typePath(of: $0) == type
            }
            guard matches.count == 1, let owner = matches.first else { return nil }
            declaration = PythonModuleClass(path: context.path, offset: owner.range.start.utf16Offset)
        default:
            return nil
        }
        if context.pythonNamespace.classFacts(at: declaration.offset)?.shadows(name) == true {
            return .opaque
        }
        return localPythonMethodResult(name, on: declaration, type: type, context: context).map(MemberReceiver.type)
    }

    private func localPythonMethodResult(
        _ name: String, on declaration: PythonModuleClass, type: [String], context: Context
    ) -> String? {
        guard let owner = entities.first(where: {
            $0.kind == .type && ExactPath.isSame($0.path, as: declaration.path)
                && $0.range.start.utf16Offset == declaration.offset
        }) else { return nil }
        let methods = entities.filter {
            $0.kind == .method && $0.name == name && MemberIndex.typePath(of: $0) == type
                && owner.body.range.utf16Range.contains($0.range.start.utf16Offset)
                && context.pythonNamespace.classFacts(at: declaration.offset)?
                .admitsMethod(name, at: $0.range.start.utf16Offset) != false
        }
        guard methods.count == 1, let method = methods.first,
              context.pythonNamespace.callable(at: method.range.start.utf16Offset)?.kind
              .exposesResult(awaited: false) != false
        else { return nil }
        return MemberDeclarations.resultType(of: method, language: .python)
    }

    private static func dottedStart(endingAt index: Int, in tokens: [SyntaxNode]) -> Int {
        var first = index
        while first >= 2, tokens[first - 1].text == ".", tokens[first - 2].isNamed,
              MemberReferences.isIdentifier(tokens[first - 2].text)
        {
            first -= 2
        }
        return first
    }

    /// The first token of the dotted name that ends at `index`, or nil when that name is an attribute of an earlier
    /// result, as `Panel` is in `factory().Panel`, which no binding in scope can name.
    static func dottedRoot(endingAt index: Int, in tokens: [SyntaxNode]) -> Int? {
        let first = dottedStart(endingAt: index, in: tokens)
        return first == 0 || tokens[first - 1].text != "." ? first : nil
    }

    /// Whether the token opens what a plain `)` closes: `(`, or a Swift string interpolation's `\(` or `\#(`. A `(`
    /// inside a string literal is part of a named token, so it opens nothing.
    private static func opensParenthesis(_ token: SyntaxNode) -> Bool {
        token.isNamed ? token.kind == "raw_str_interpolation_start" : token.text == "(" || token.text == "\\("
    }
}
