extension ScriptInvocationEffects {
    private enum Initialization {
        case initialized, maybeInitialized, uninitialized
    }

    private func lexicalLocation(of node: SyntaxNode) -> Location? {
        flow.binding(node.text, at: node.range.start.utf16Offset)?.scriptScope.map {
            Location(name: node.text, scope: $0)
        }
    }

    private func initialization(of location: Location, in state: State, context: Context) -> Initialization {
        guard let declaration = flow.lexicalInitializations[location] else { return .initialized }
        if state.initialized.contains(location) {
            return .initialized
        }
        let enteredByReplay = context.active.contains { callable in
            flow.callableNodes[callable]?.firstChild(fieldName: "body")?.range.utf16Range
                .contains(location.scope.lowerBound) == true
        }
        if !enteredByReplay, declaration <= offset {
            return .initialized
        }
        return state.maybeInitialized.contains(location) ? .maybeInitialized : .uninitialized
    }

    mutating func visitRead(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        guard let location = lexicalLocation(of: node) else { return true }
        switch initialization(of: location, in: state, context: context) {
        case .initialized:
            return true
        case .maybeInitialized:
            recordPossibleThrow(in: &state)
            state.initialized.insert(location)
            return true
        case .uninitialized:
            stop(Path(exit: .thrown, state: state))
            return false
        }
    }

    mutating func writeBinding(
        _ write: Mutation, declaring: Bool, state: inout State, context: Context
    ) -> Bool {
        if declaring {
            applyWrite(write, definite: true, to: &state)
            return true
        }
        let initialization = initialization(of: write.location, in: state, context: context)
        if flow.immutableLocations.contains(write.location) || initialization == .uninitialized {
            stop(Path(exit: .thrown, state: state))
            return false
        }
        if initialization == .maybeInitialized {
            recordPossibleThrow(in: &state)
            state.initialized.insert(write.location)
        }
        applyWrite(write, definite: initialization == .initialized, to: &state)
        return true
    }

    static func isBindingTarget(_ child: SyntaxNode, of parent: SyntaxNode) -> Bool {
        switch parent.kind {
        case "variable_declarator", "class_declaration", "abstract_class_declaration":
            child.fieldName == "name"
        case "catch_clause":
            child.fieldName == "parameter"
        case "assignment_expression":
            child.fieldName == "left"
                && ["identifier", "array_pattern", "object_pattern"].contains(child.kind)
        case "pair":
            child.fieldName == "key" && child.kind != "computed_property_name"
        default:
            false
        }
    }

    /// Evaluate the expressions in a binding pattern without reading the names it binds.
    mutating func visitPatternExpressions(_ node: SyntaxNode, state: inout State, context: Context) -> Bool {
        switch node.kind {
        case "identifier", "shorthand_property_identifier_pattern", "property_identifier", "string", "number":
            return true
        case "array_pattern", "object_pattern", "rest_pattern":
            return node.children.filter(Self.isOperand).allSatisfy {
                visitPatternExpressions($0, state: &state, context: context)
            }
        case "pair_pattern":
            if let key = node.firstChild(fieldName: "key"), key.kind == "computed_property_name",
               !visit(key, state: &state, context: context)
            {
                return false
            }
            return node.firstChild(fieldName: "value").map {
                visitPatternExpressions($0, state: &state, context: context)
            } ?? true
        case "assignment_pattern", "object_assignment_pattern":
            if let right = node.firstChild(fieldName: "right"), !visit(right, state: &state, context: context) {
                return false
            }
            return node.firstChild(fieldName: "left").map {
                visitPatternExpressions($0, state: &state, context: context)
            } ?? true
        default:
            return visit(node, state: &state, context: context)
        }
    }

    private struct PatternValue {
        let callback: ScriptCallbackValue
        let hint: ReceiverTypeHint
        var isUndefined = false
        var isDefined = false
        var elements: [Self]?
        var fields: [String: Self]?

        static let unknown = Self(callback: ScriptCallbackValue(), hint: ReceiverTypeHint())
        static let undefined = Self(
            callback: ScriptCallbackValue(truth: .nullish), hint: ReceiverTypeHint(), isUndefined: true
        )
    }

    mutating func visitDestructuring(
        target: SyntaxNode, value: SyntaxNode, state: inout State, context: Context
    ) -> Bool {
        guard let source = evaluatePatternValue(value, state: &state, context: context) else { return false }
        return assignPattern(target, value: source, state: &state, context: context)
    }

    private mutating func assignPattern(
        _ target: SyntaxNode, value: PatternValue, state: inout State, context: Context
    ) -> Bool {
        switch target.kind {
        case "identifier", "shorthand_property_identifier_pattern":
            guard let location = lexicalLocation(of: target) else {
                recordPossibleThrow(in: &state)
                return true
            }
            let write = Mutation(location: location, hint: value.hint, callback: value.callback, site: target.id)
            return writeBinding(write, declaring: false, state: &state, context: context)
        case "array_pattern":
            return assignArrayMembers(target, elements: value.elements, state: &state, context: context)
        case "object_pattern":
            for child in target.children where Self.isOperand(child) {
                if !assignObjectMember(child, from: value, state: &state, context: context) {
                    return false
                }
            }
            return true
        case "assignment_pattern", "object_assignment_pattern":
            return assignDefault(target, value: value, state: &state, context: context)
        case "rest_pattern":
            guard let binding = target.children.first(where: Self.isOperand) else { return true }
            return assignPattern(binding, value: .unknown, state: &state, context: context)
        default:
            guard visit(target, state: &state, context: context) else { return false }
            recordPossibleThrow(in: &state)
            return true
        }
    }

    private mutating func assignArrayMembers(
        _ target: SyntaxNode, elements: [PatternValue]?, state: inout State, context: Context
    ) -> Bool {
        var index = 0
        for child in target.children {
            if child.kind == "," {
                index += 1
            } else if Self.isOperand(child) {
                if elements == nil {
                    recordPossibleThrow(in: &state)
                }
                let element = elements.map { index < $0.count ? $0[index] : .undefined } ?? .unknown
                if !assignPattern(child, value: element, state: &state, context: context) {
                    return false
                }
            }
        }
        return true
    }

    private mutating func assignDefault(
        _ target: SyntaxNode, value: PatternValue, state: inout State, context: Context
    ) -> Bool {
        guard let left = target.firstChild(fieldName: "left"), let right = target.firstChild(fieldName: "right")
        else { return true }
        if value.isUndefined {
            guard let fallback = evaluatePatternValue(right, state: &state, context: context) else { return false }
            return assignPattern(left, value: fallback, state: &state, context: context)
        }
        if value.isDefined {
            return assignPattern(left, value: value, state: &state, context: context)
        }
        flushThrows()
        var defaulted = state
        if let fallback = evaluatePatternValue(right, state: &defaulted, context: context),
           assignPattern(left, value: fallback, state: &defaulted, context: context)
        {
            flushThrows()
            if assignPattern(left, value: value, state: &state, context: context) {
                flushThrows()
                state = joined([state, defaulted])
            } else {
                state = defaulted
            }
            return true
        }
        flushThrows()
        state.uninterrupted = false
        return assignPattern(left, value: value, state: &state, context: context)
    }

    private mutating func assignObjectMember(
        _ child: SyntaxNode, from source: PatternValue, state: inout State, context: Context
    ) -> Bool {
        let pair = child.kind == "pair_pattern"
        let keyNode = pair ? child.firstChild(fieldName: "key") :
            child.kind == "object_assignment_pattern" ? child.firstChild(fieldName: "left") : child
        if let keyNode, keyNode.kind == "computed_property_name", !visit(keyNode, state: &state, context: context) {
            return false
        }
        let key = keyNode.flatMap(Self.simplePropertyName)
        if source.fields == nil || key == nil {
            recordPossibleThrow(in: &state)
        }
        // Missing own properties can still be inherited.
        let value = key.flatMap { source.fields?[$0] } ?? .unknown
        let target = pair ? child.firstChild(fieldName: "value") : child
        return target.map { assignPattern($0, value: value, state: &state, context: context) } ?? true
    }

    private mutating func evaluatePatternValue(
        _ node: SyntaxNode, state: inout State, context: Context
    ) -> PatternValue? {
        guard let value = ScriptReceiverFlow.resultOperand(in: node) else {
            return visit(node, state: &state, context: context) ? .unknown : nil
        }
        if value.kind == "array", !value.children.contains(where: { $0.kind == "spread_element" }) {
            return evaluateArray(value, state: &state, context: context)
        }
        if let fields = Self.ownDataProperties(value) {
            guard consumeVisit() else { return nil }
            var result = PatternValue(callback: .init(truth: .truthy), hint: ReceiverTypeHint(), isDefined: true)
            var members: [String: PatternValue] = [:]
            for (name, expression) in fields {
                guard let field = evaluatePatternValue(expression, state: &state, context: context) else { return nil }
                members[name] = field
            }
            result.fields = members
            return result
        }
        guard visit(node, state: &state, context: context) else { return nil }
        if value.kind == "unary_expression", value.firstChild(fieldName: "operator")?.kind == "void" {
            return .undefined
        }
        return PatternValue(
            callback: flow.callbackValue(of: value) { capture($0, in: state) },
            hint: flow.literal(value),
            isDefined: ["number", "string", "template_string", "true", "false", "null", "regex", "array", "object"]
                .contains(value.kind)
        )
    }

    private mutating func evaluateArray(
        _ array: SyntaxNode, state: inout State, context: Context
    ) -> PatternValue? {
        guard consumeVisit() else { return nil }
        var elements: [PatternValue] = []
        var element: PatternValue?
        for child in array.children {
            if child.kind == "," {
                elements.append(element ?? .undefined)
                element = nil
            } else if Self.isOperand(child) {
                guard let evaluated = evaluatePatternValue(child, state: &state, context: context) else { return nil }
                element = evaluated
            }
        }
        if let element {
            elements.append(element)
        }
        return PatternValue(
            callback: .init(truth: .truthy), hint: ReceiverTypeHint(), isDefined: true, elements: elements
        )
    }

    static func isPlainLiteralRead(_ node: SyntaxNode) -> Bool {
        guard node.kind == "member_expression",
              let object = ScriptReceiverFlow.callbackOperand(node.firstChild(fieldName: "object")),
              let key = node.firstChild(fieldName: "property").flatMap(simplePropertyName)
        else { return false }
        return ownDataProperties(object)?.contains { $0.0 == key } == true
    }

    private static func ownDataProperties(_ node: SyntaxNode) -> [(String, SyntaxNode)]? {
        guard node.kind == "object" else { return nil }
        var fields: [(String, SyntaxNode)] = []
        for child in node.children where isOperand(child) {
            let pair = child.kind == "pair"
            guard let key = (pair ? child.firstChild(fieldName: "key") : child).flatMap(simplePropertyName),
                  key != "__proto__", let value = pair ? child.firstChild(fieldName: "value") : child
            else { return nil }
            fields.append((key, value))
        }
        return fields
    }

    private static func simplePropertyName(_ node: SyntaxNode) -> String? {
        switch node.kind {
        case "identifier", "property_identifier", "shorthand_property_identifier",
             "shorthand_property_identifier_pattern":
            node.text
        default:
            nil
        }
    }
}
