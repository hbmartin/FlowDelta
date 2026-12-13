import FlowDeltaCore
import FlowDeltaParse

/// Collects definitions and uses from syntax by a language's binding rules.
struct BindingWalker {
    let rules: LanguageBindingRules
    private(set) var definitions: Set<String> = []
    private(set) var possibleDefinitions: Set<String> = []
    private var continues = true
    /// Uses that come before any definition of their name in evaluation order, which a closure captures.
    private(set) var freeUses: Set<String> = []
    /// Definitions that declare a new name in the innermost scope, such as Go's `x := 1` and `var x int`, rather
    /// than assign an existing one.
    private(set) var declarations: Set<String> = []

    init(rules: LanguageBindingRules) {
        self.rules = rules
    }

    mutating func walk(_ node: SyntaxNode) {
        guard continues else { return }
        let kind = node.kind
        if rules.identifierKinds.contains(kind) {
            use(node.text)
        } else if kind == "comment" || rules.nonLocalKinds.contains(kind) || rules.opaqueKinds.contains(kind) {
            return
        } else if rules.tokenTreeKinds.contains(kind) {
            walkTokenTree(node)
        } else if kind == "conditional_expression" {
            walkConditionalExpression(node)
        } else if rules.capitalizedPatternNamesAreConstants, walkRustControl(node) {
            return
        } else if rules.scopedKinds.contains(kind) {
            walkScoped(node)
        } else if kind == "import_statement" || kind == "import_from_statement" {
            walkImport(node)
        } else if rules.blockScopeKinds.contains(kind) {
            walkBlock(node)
        } else if let field = rules.targetFields[kind] {
            walkAssignment(node, targetField: field)
        } else if let keyTypes = rules.evaluatedKeyLiterals[kind],
                  let type = node.firstChild(fieldName: "type"), keyTypes.contains(type.kind)
        {
            if let body = node.firstChild(fieldName: "body") {
                walkLiteralValue(body, type: type)
            }
        } else {
            walkDeclarationOrChildren(node)
        }
    }

    mutating func read(_ names: Set<String>) {
        for name in names.sorted() {
            use(name)
        }
    }

    private mutating func use(_ name: String) {
        let name = rules.capitalizedPatternNamesAreConstants ? RustModules.identifier(name) : name
        if !definitions.contains(name) {
            freeUses.insert(name)
        }
    }

    private mutating func define(_ name: String, declaring: Bool = false) {
        let name = rules.capitalizedPatternNamesAreConstants ? RustModules.identifier(name) : name
        definitions.insert(name)
        possibleDefinitions.remove(name)
        if declaring {
            declarations.insert(name)
        }
    }

    private mutating func walkConditionalExpression(_ node: SyntaxNode) {
        let expressions = node.children.filter {
            $0.isNamed && $0.kind != "comment" && $0.kind != "line_continuation"
        }
        guard expressions.count == 3 else {
            walkChildren(of: node)
            return
        }
        // Python's grammar stores the result before the condition, but evaluates the condition first.
        walk(expressions[1])
        var alternative = self
        walk(expressions[0])
        alternative.walk(expressions[2])

        let definite = definitions.intersection(alternative.definitions)
        possibleDefinitions.formUnion(alternative.possibleDefinitions)
        possibleDefinitions.formUnion(definitions.union(alternative.definitions))
        possibleDefinitions.subtract(definite)
        definitions = definite
        freeUses.formUnion(alternative.freeUses)
    }

    /// Declarations, aliases, member accesses and keyed elements, or else every child.
    private mutating func walkDeclarationOrChildren(_ node: SyntaxNode) {
        let kind = node.kind
        if rules.nestedDeclarationKinds.contains(kind) {
            walkDefinitionTime(node)
            let declaration = node.firstChild(fieldName: "definition") ?? node
            if declaration.kind == "class_definition", let body = declaration.firstChild(fieldName: "body") {
                var suite = BindingWalker(rules: rules)
                suite.walk(body)
                read(suite.freeUses)
            }
            if let name = declaration.firstChild(fieldName: "name"), rules.identifierKinds.contains(name.kind) {
                define(name.text)
            }
        } else if rules.declarationKinds.contains(kind) {
            for child in node.children where !isType(child) && child.fieldName != "name" {
                walk(child)
            }
            for child in node.children where child.fieldName == "name" && rules.identifierKinds.contains(child.kind) {
                define(child.text, declaring: true)
            }
        } else if rules.aliasKinds.contains(kind) {
            bind(node, alsoUse: false)
        } else if let macro = node.firstChild(fieldName: "macro"), !rules.formatMacros.isEmpty {
            readFormatArguments(of: node, named: macro.text)
            walkChildren(of: node, skipping: macro)
        } else if let member = rules.memberFields[kind] {
            for child in node.children where child.fieldName != member {
                walk(child)
            }
        } else if rules.keyedKinds.contains(kind) {
            walkKeyed(node)
        } else {
            walkChildren(of: node)
        }
    }

    private mutating func walkBlock(_ node: SyntaxNode) {
        let enclosingDefinitions = definitions
        let enclosingDeclarations = declarations
        declarations = []
        walkChildren(of: node)
        definitions.subtract(declarations.subtracting(enclosingDefinitions))
        declarations = enclosingDeclarations
    }

    private mutating func walkImport(_ node: SyntaxNode) {
        for name in node.children where name.fieldName == "name" {
            if let alias = name.firstChild(fieldName: "alias") {
                define(alias.text)
            } else if let first = name.children.first(where: { rules.identifierKinds.contains($0.kind) }) {
                define(first.text)
            }
        }
    }

    mutating func walkPattern(_ node: SyntaxNode) {
        switch node.kind {
        case "dotted_name":
            let names = node.children.filter { rules.identifierKinds.contains($0.kind) }
            if names.count == 1, let name = names.first, name.text != "_" {
                define(name.text)
            } else if let first = names.first {
                use(first.text)
            }
        case "splat_pattern", "as_pattern":
            for child in node.children where child.isNamed {
                if rules.identifierKinds.contains(child.kind), child.text != "_" {
                    define(child.text)
                } else {
                    walkPattern(child)
                }
            }
        case "class_pattern", "keyword_pattern":
            let named = node.children.filter(\.isNamed)
            if node.kind == "class_pattern", let head = named.first {
                walkPatternReference(head)
            }
            for child in named.dropFirst() {
                walkPattern(child)
            }
        default:
            for child in node.children where child.isNamed {
                if child.fieldName == "key" {
                    walkPatternReference(child)
                } else {
                    walkPattern(child)
                }
            }
        }
    }

    private mutating func walkPatternReference(_ node: SyntaxNode) {
        if node.kind == "dotted_name",
           let root = node.children.first(where: { rules.identifierKinds.contains($0.kind) })
        {
            use(root.text)
        } else {
            walk(node)
        }
    }

    /// Reads what a nested declaration evaluates when it is declared: its decorators, default values and base
    /// classes. Its body, names and annotations are not read.
    private mutating func walkDefinitionTime(_ node: SyntaxNode) {
        for child in node.children where child.fieldName != "body" && !isType(child) {
            if rules.definitionTimeKinds.contains(child.kind) || rules.definitionTimeFields
                .contains(child.fieldName ?? "")
            {
                walk(child)
            } else if !rules.identifierKinds.contains(child.kind) {
                walkDefinitionTime(child)
            }
        }
    }

    /// Walks children, binding an identifier that follows an `as` token (`except E as e`, `import a as b`).
    private mutating func walkChildren(of node: SyntaxNode, skipping skipped: SyntaxNode? = nil) {
        var afterAs = false
        for child in node.children where !isType(child) && child.id != skipped?.id {
            if afterAs, rules.identifierKinds.contains(child.kind) {
                define(child.text)
            } else {
                walk(child)
            }
            afterAs = !child.isNamed && child.text == "as"
        }
    }

    /// Walks a condition, loop or switch header: its binding rules apply, but its bodies are separate nodes.
    mutating func walkHeader(of statement: SyntaxNode, skipping isBody: (SyntaxNode) -> Bool) {
        if let field = rules.targetFields[statement.kind] {
            walkAssignment(statement, targetField: field, skipping: isBody)
        } else {
            for child in statement.children where !isBody(child) && !isType(child) {
                walk(child)
            }
        }
    }

    private mutating func walkAssignment(
        _ node: SyntaxNode,
        targetField field: String,
        skipping isSkipped: (SyntaxNode) -> Bool = { _ in false }
    ) {
        if node.kind != "let_declaration", let valueField = rules.valueFields[node.kind],
           node.firstChild(fieldName: valueField) == nil
        {
            // An annotation without a value, such as `x: int`, writes nothing.
            return
        }
        let target = field.isEmpty ? node.children.first(where: \.isNamed) : node.firstChild(fieldName: field)
        let operatorText = node.firstChild(fieldName: "operator")?.text
            ?? node.children.first { !$0.isNamed && $0.text.hasSuffix("=") }?.text
        let compound = rules.compoundKinds.contains(node.kind)
            || (rules.operatorAssignmentKinds.contains(node.kind) && operatorText != "=" && operatorText != ":=")
        let declaring = rules.declaringKinds.contains(node.kind)
            || operatorText.map(rules.declaringOperators.contains) ?? false
        // The value is evaluated before the target is written, so `x := x + 1` reads the previous `x`.
        for child in node.children where !isType(child) && !isSkipped(child) && child.id != target?.id {
            walk(child)
        }
        if let target, !isType(target), !isSkipped(target) {
            bind(
                target, alsoUse: compound, declaring: declaring, rustPattern: node.kind == "let_condition"
            )
        }
    }

    /// Binds the identifiers a target names; member and index targets only read their operands.
    mutating func bind(_ target: SyntaxNode, alsoUse: Bool, declaring: Bool = false, rustPattern: Bool = false) {
        if rules.identifierKinds.contains(target.kind) {
            let constant = rustPattern && rules.capitalizedPatternNamesAreConstants
                && target.kind == "identifier" && target.text.first?.isUppercase == true
            if alsoUse || constant {
                use(target.text)
            }
            if !constant {
                define(target.text, declaring: declaring)
            }
        } else if rules.targetGroupKinds.contains(target.kind) || rules.aliasKinds.contains(target.kind) {
            for child in target.children where child.isNamed && !isPatternLabel(child, of: target) {
                let explicit = target.kind == "mut_pattern" || target.kind == "ref_pattern"
                bind(child, alsoUse: alsoUse, declaring: declaring, rustPattern: rustPattern && !explicit)
            }
        } else {
            walk(target)
        }
    }

    /// Whether a pattern's child names its type or a field rather than a binding, as a Rust tuple struct pattern's
    /// path and a struct pattern's `x` in `Point { x: px }` do; the shorthand `Point { x }` binds `x`.
    private func isPatternLabel(_ child: SyntaxNode, of pattern: SyntaxNode) -> Bool {
        guard rules.capitalizedPatternNamesAreConstants else { return false }
        return isType(child) || child.fieldName == "name" && pattern.firstChild(fieldName: "pattern") != nil
    }

    /// A keyword argument's or struct field's key is a name, not a variable; its value is read.
    private mutating func walkKeyed(_ node: SyntaxNode) {
        let named = node.children.filter(\.isNamed)
        for (index, child) in named.enumerated() {
            let isKey = child.fieldName == "name" || (index == 0 && named.count > 1 && isBareIdentifier(child))
            if !isKey {
                walk(child)
            }
        }
    }

    private func isBareIdentifier(_ node: SyntaxNode) -> Bool {
        if rules.identifierKinds.contains(node.kind) {
            return true
        }
        let named = node.children.filter(\.isNamed)
        return named.count == 1 && isBareIdentifier(named[0])
    }

    /// A map literal's keys and an array or slice literal's index keys are values it reads, unlike a struct
    /// literal's field labels.
    private mutating func walkLiteralValue(_ node: SyntaxNode, type: SyntaxNode) {
        let elementType = type.firstChild(fieldName: "value") ?? type.firstChild(fieldName: "element")
        let evaluatedKeys = rules.evaluatedKeyLiterals["composite_literal", default: []].contains(type.kind)
        for element in node.children where element.isNamed {
            if let key = element.firstChild(fieldName: "key"), evaluatedKeys {
                walk(key)
            }
            let value = element.firstChild(fieldName: "value") ?? element
            if let nested = value.children.first(where: { $0.kind == "literal_value" }), let elementType {
                walkLiteralValue(nested, type: elementType)
            } else {
                walk(value)
            }
        }
    }

    /// A lambda, comprehension or function literal reads outer names but keeps the names it binds.
    private mutating func walkScoped(_ node: SyntaxNode) {
        if node.children.contains(where: { rules.comprehensionClauseKinds.contains($0.kind) }) {
            walkComprehension(node)
            return
        }
        var inner = BindingWalker(rules: rules)
        var bound: Set<String> = []
        for child in node.children where !isType(child) {
            guard rules.scopedBindingFields.contains(child.fieldName ?? "") else {
                inner.walk(child)
                continue
            }
            let parameters = rules.identifierKinds.contains(child.kind) ? [child] : child.children.filter(\.isNamed)
            for parameter in parameters {
                bound.formUnion(rules.declaredNames(ofParameter: parameter))
                // Default values are evaluated where the lambda or literal is created.
                for value in parameter.children where value.fieldName == "value" {
                    walk(value)
                }
            }
        }
        read(inner.freeUses.subtracting(bound))
    }

    /// A comprehension's loop targets stay inside it. Its first iterable is evaluated in the enclosing scope, and an
    /// assignment expression inside it binds in the enclosing scope (PEP 572).
    private mutating func walkComprehension(_ node: SyntaxNode) {
        var inner = BindingWalker(rules: rules)
        var targets: Set<String> = []
        var isFirstClause = true
        for child in node.children where child.isNamed && child.fieldName != "body" && !isType(child) {
            guard rules.comprehensionClauseKinds.contains(child.kind) else {
                inner.walk(child)
                continue
            }
            let field = rules.targetFields[child.kind] ?? "left"
            for part in child.children where part.fieldName != field && !isType(part) {
                if isFirstClause, part.fieldName == "right" {
                    walk(part)
                } else {
                    inner.walk(part)
                }
            }
            if let target = child.firstChild(fieldName: field) {
                targets.formUnion(inner.bindComprehensionTarget(target))
            }
            isFirstClause = false
        }
        if let body = node.firstChild(fieldName: "body") {
            inner.walk(body)
        }
        read(inner.freeUses.subtracting(targets))
        if node.kind != "generator_expression" {
            let possible = inner.definitions.union(inner.possibleDefinitions).subtracting(targets)
            possibleDefinitions.formUnion(possible.subtracting(definitions))
        }
    }

    private mutating func bindComprehensionTarget(_ target: SyntaxNode) -> Set<String> {
        if rules.identifierKinds.contains(target.kind) {
            define(target.text)
            return [target.text]
        }
        if rules.targetGroupKinds.contains(target.kind) {
            var names: Set<String> = []
            for child in target.children where child.isNamed {
                names.formUnion(bindComprehensionTarget(child))
            }
            return names
        }
        walk(target)
        return []
    }

    private func isType(_ node: SyntaxNode) -> Bool {
        rules.typeFields.contains(node.fieldName ?? "")
    }
}

extension BindingWalker {
    private mutating func walkRustControl(_ node: SyntaxNode) -> Bool {
        switch node.kind {
        case "return_expression":
            walkChildren(of: node)
            continues = false
        case "if_expression", "while_expression":
            walkRustConditionalControl(node)
        case "match_expression", "for_expression":
            walkRustValueControl(node)
        case "loop_expression":
            walkRustLoop(node)
        case "let_chain", "binary_expression":
            guard isRustShortCircuit(node) else { return false }
            let branches = rustConditionBranches(node)
            mergeBranches([branches.bindings.removing(from: branches.success), branches.failure])
        default:
            return false
        }
        return true
    }

    /// Only its own `break` leaves a `loop`, so a body that returns after one still goes on to what follows the
    /// loop, where its writes may reach. A body that returns without one ends the walk.
    private mutating func walkRustLoop(_ node: SyntaxNode) {
        var iteration = self
        iteration.walkChildren(of: node)
        guard !iteration.continues, Self.rustLoopBreaks(node) else {
            self = iteration
            return
        }
        iteration.continues = true
        mergeBranches([self, iteration])
    }

    /// Branch facts include the incoming definitions. Only definitions shared by every path can kill an earlier one.
    private mutating func mergeBranches(_ branches: [Self]) {
        guard !branches.isEmpty else { return }
        for branch in branches {
            freeUses.formUnion(branch.freeUses)
        }
        let continuing = branches.filter(\.continues)
        continues = !continuing.isEmpty
        guard let first = continuing.first else { return }
        definitions = continuing.dropFirst().reduce(first.definitions) { $0.intersection($1.definitions) }
        possibleDefinitions = continuing.reduce(into: []) { possible, branch in
            possible.formUnion(branch.possibleDefinitions.union(branch.definitions))
        }
        possibleDefinitions.subtract(definitions)
    }

    /// Pattern and condition declarations are local. Restore the surrounding binding for any shadowed name.
    private func leavingScope(of outer: Self) -> Self {
        var result = self
        result.definitions.subtract(declarations)
        result.definitions.formUnion(outer.definitions.intersection(declarations))
        result.possibleDefinitions.subtract(declarations)
        result.possibleDefinitions.formUnion(outer.possibleDefinitions.intersection(declarations))
        result.declarations = outer.declarations
        return result
    }

    private func isRustShortCircuit(_ node: SyntaxNode) -> Bool {
        if node.kind == "let_chain" {
            return true
        }
        guard node.kind == "binary_expression", let op = node.firstChild(fieldName: "operator") else { return false }
        return op.text == "&&" || op.text == "||"
    }

    /// Reaching facts for the outer bindings a successful condition shadows, saved before each binding.
    private struct ConditionBindings {
        var names: Set<String> = []
        var definite: Set<String> = []
        var possible: Set<String> = []
        var declared: Set<String> = []

        mutating func append(_ later: Self) {
            let new = later.names.subtracting(names)
            names.formUnion(new)
            definite.formUnion(later.definite.intersection(new))
            possible.formUnion(later.possible.intersection(new))
            declared.formUnion(later.declared.intersection(new))
        }

        func removing(from branch: BindingWalker) -> BindingWalker {
            var outer = branch
            outer.definitions.subtract(names)
            outer.definitions.formUnion(definite)
            outer.possibleDefinitions.subtract(names)
            outer.possibleDefinitions.formUnion(possible)
            outer.declarations.subtract(names)
            outer.declarations.formUnion(declared)
            return outer
        }
    }

    private struct ConditionBranches {
        var success: BindingWalker
        var failure: BindingWalker
        var bindings = ConditionBindings()
    }

    /// Both paths include evaluation effects. Only success keeps condition bindings in scope.
    private func rustConditionBranches(_ node: SyntaxNode) -> ConditionBranches {
        if node.kind == "let_chain" {
            var success = self
            var bindings = ConditionBindings()
            var failures: [Self] = []
            for term in node.children where term.isNamed && term.kind != "comment" {
                let branch = success.rustConditionBranches(term)
                failures.append(bindings.removing(from: branch.failure))
                bindings.append(branch.bindings)
                success = branch.success
            }
            var failure = self
            failure.mergeBranches(failures)
            return ConditionBranches(success: success, failure: failure, bindings: bindings)
        }
        if isRustShortCircuit(node), let lhs = node.firstChild(fieldName: "left"),
           let rhs = node.firstChild(fieldName: "right")
        {
            let first = rustConditionBranches(lhs)
            if node.firstChild(fieldName: "operator")?.text == "&&" {
                var second = first.success.rustConditionBranches(rhs)
                var failure = first.failure
                failure.mergeBranches([first.failure, first.bindings.removing(from: second.failure)])
                second.failure = failure
                var bindings = first.bindings
                bindings.append(second.bindings)
                second.bindings = bindings
                return second
            }
            let second = first.failure.rustConditionBranches(rhs)
            var success = self
            success.mergeBranches([
                first.bindings.removing(from: first.success), second.bindings.removing(from: second.success)
            ])
            return ConditionBranches(success: success, failure: second.failure)
        }
        var evaluation = self
        guard node.kind == "let_condition", let pattern = node.firstChild(fieldName: "pattern") else {
            evaluation.walk(node)
            return ConditionBranches(success: evaluation, failure: evaluation)
        }
        evaluation.walkChildren(of: node, skipping: pattern)
        var success = evaluation
        success.declarations = []
        success.bind(pattern, alsoUse: false, declaring: true, rustPattern: true)
        let names = success.declarations
        success.declarations.formUnion(evaluation.declarations)
        // A failed pattern also evaluates pattern constants, but binds none of its names.
        evaluation.freeUses.formUnion(success.freeUses)
        return ConditionBranches(
            success: success,
            failure: evaluation,
            bindings: ConditionBindings(
                names: names,
                definite: evaluation.definitions.intersection(names),
                possible: evaluation.possibleDefinitions.intersection(names),
                declared: evaluation.declarations.intersection(names)
            )
        )
    }

    private mutating func walkRustConditionalControl(_ node: SyntaxNode) {
        guard let condition = node.firstChild(fieldName: "condition") else {
            walkChildren(of: node)
            return
        }
        var branches = rustConditionBranches(condition)
        let isLoop = node.kind == "while_expression"
        if let body = node.firstChild(fieldName: isLoop ? "body" : "consequence") {
            branches.success.walk(body)
        }
        if let body = node.firstChild(fieldName: "alternative") {
            branches.failure.walk(body)
        }
        // A while loop has a zero-iteration path even when its body never continues.
        mergeBranches([branches.bindings.removing(from: branches.success), branches.failure])
    }

    /// A Rust match or loop used as the value of a larger expression.
    private mutating func walkRustValueControl(_ node: SyntaxNode) {
        if let value = node.firstChild(fieldName: "value") {
            walk(value)
        }
        guard let body = node.firstChild(fieldName: "body") else { return }
        if node.kind == "for_expression" {
            var iteration = self
            iteration.declarations = []
            if let pattern = node.firstChild(fieldName: "pattern") {
                iteration.bind(pattern, alsoUse: false, declaring: true, rustPattern: true)
            }
            iteration.walk(body)
            mergeBranches([self, iteration.leavingScope(of: self)])
            return
        }

        var next = self
        var completed: [Self] = []
        for arm in body.children where arm.kind == "match_arm" {
            var branch = next
            branch.declarations = []
            var guardBindings = ConditionBindings()
            if let pattern = arm.firstChild(fieldName: "pattern") {
                let parts = pattern.children.filter { $0.fieldName != "condition" && $0.kind != "if"
                    && $0.kind != "comment"
                }
                for child in parts where child.isNamed {
                    branch.bind(child, alsoUse: false, declaring: true, rustPattern: true)
                }
                if let condition = pattern.firstChild(fieldName: "condition") {
                    let guarded = branch.rustConditionBranches(condition)
                    branch = guarded.success
                    guardBindings = guarded.bindings
                    let failure = guarded.failure.leavingScope(of: next)
                    if parts.count == 1, parts[0].text == "_" {
                        next = failure
                    } else {
                        next.mergeBranches([next, failure])
                    }
                }
            }
            if let value = arm.firstChild(fieldName: "value") {
                branch.walk(value)
            }
            completed.append(guardBindings.removing(from: branch).leavingScope(of: self))
        }
        mergeBranches(completed)
    }
}
