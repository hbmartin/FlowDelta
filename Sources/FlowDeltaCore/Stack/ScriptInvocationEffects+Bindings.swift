extension ScriptInvocationEffects {
    mutating func patternEffects(_ target: SyntaxNode, source: SyntaxNode, declaring: Bool)
        -> (writes: [Mutation], definite: Set<StableID>)
    {
        var state = State(values: [:])
        let context = Context(active: [], mode: .completion)
        let continues = visitDestructuring(
            target: target, value: source, declaring: declaring, state: &state, context: context, evaluating: false
        )
        if exhausted {
            widen([target], state: &state)
        }
        return (Array(state.writes), continues && !exhausted ? state.definite : [])
    }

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
        // A callable created inside a generator body runs after the generator's formals are bound.
        if flow.generatorFormalLocations.contains(location), context.active.contains(where: { callable in
            flow.callableNodes[callable].map { location.scope.contains($0.range.start.utf16Offset) } == true
        }) {
            return .initialized
        }
        let enteredByReplay = context.active.contains { callable in
            flow.callableNodes[callable]?.firstChild(fieldName: "body")?.range.utf16Range
                .contains(location.scope.lowerBound) == true
        }
        if flow.generatorFormalLocations.contains(location), enteredByReplay {
            return state.maybeInitialized.contains(location) ? .maybeInitialized : .uninitialized
        }
        if !enteredByReplay, declaration <= offset {
            return .initialized
        }
        let mayRunAfterInitialization = context.deferredScope.map { !$0.contains(location.scope.lowerBound) } == true
        return state.maybeInitialized
            .contains(location) || mayRunAfterInitialization ? .maybeInitialized : .uninitialized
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
            if flow.lexicalInitializations[write.location] != nil {
                initialize(write.location, in: &state)
            }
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
        case "variable_declarator", "class", "class_expression", "class_declaration", "abstract_class_declaration":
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

    enum PatternPresence: Hashable, Sendable {
        case unknown, undefined, null, defined
    }

    struct PatternValue: Hashable, Sendable {
        let callback: ScriptCallbackValue
        let hint: ReceiverTypeHint
        var presence: PatternPresence = .unknown
        var elements: [Self]?
        var fields: [String: Self]?

        static let unknown = Self(callback: ScriptCallbackValue(), hint: ReceiverTypeHint())
        static let undefined = Self(
            callback: ScriptCallbackValue(truth: .nullish), hint: ReceiverTypeHint(), presence: .undefined
        )
    }

    mutating func initializeGeneratorParameters(
        of closure: SyntaxNode, arguments: [PatternValue]?, state: inout State, context: Context
    ) -> Bool {
        for (index, formal) in flow.callbackFormals(in: closure).enumerated() {
            let target = formal.firstChild(fieldName: "pattern") ?? formal
            let value: PatternValue = if target.kind == "rest_pattern" {
                PatternValue(
                    callback: .init(truth: .truthy),
                    hint: ReceiverTypeHint(),
                    presence: .defined,
                    elements: arguments.map { Array($0.dropFirst(index)) }
                )
            } else {
                arguments.map { $0.indices.contains(index) ? $0[index] : .undefined } ?? .unknown
            }
            if let initializer = formal.firstChild(fieldName: "value"), target.id != formal.id {
                if !assignDefault(
                    target, initializer: initializer, value: value, declaring: true, state: &state, context: context
                ) {
                    return false
                }
            } else {
                // Rest formals receive the array assembled from the remaining actual arguments.
                let binding = target.kind == "rest_pattern" ? target.children.first(where: Self.isOperand) : target
                if let binding,
                   !assignPattern(binding, value: value, declaring: true, state: &state, context: context)
                {
                    return false
                }
            }
        }
        return true
    }

    /// Formals widened instead of bound still exist once the generator object does, so a later advance can read them.
    func initializeWidenedFormals(of closure: SyntaxNode, scope: Range<Int>, state: inout State) {
        let names = flow.callbackFormals(in: closure).flatMap {
            ScriptReceiverFlow.names(in: $0.firstChild(fieldName: "pattern") ?? $0)
        }
        for name in names {
            let location = Location(name: name, scope: scope)
            state.initialized.insert(location)
            state.maybeInitialized.insert(location)
        }
    }

    mutating func visitDestructuring(
        target: SyntaxNode,
        value: SyntaxNode,
        declaring: Bool,
        state: inout State,
        context: Context,
        evaluating: Bool = true
    ) -> Bool {
        guard let source = evaluatePatternValue(value, state: &state, context: context, evaluating: evaluating)
        else { return false }
        return assignPattern(target, value: source, declaring: declaring, state: &state, context: context)
    }

    mutating func visitIterationPattern(
        _ target: SyntaxNode, in loop: SyntaxNode, state: inout State, context: Context
    ) -> Bool {
        let declaring = loop.firstChild(fieldName: "kind") != nil
        guard loop.firstChild(fieldName: "operator")?.text == "of",
              let collection = loop.firstChild(fieldName: "right"),
              let source = evaluatePatternValue(collection, state: &state, context: context, evaluating: false),
              let elements = source.elements, !elements.isEmpty
        else { return assignPattern(target, value: .unknown, declaring: declaring, state: &state, context: context) }
        var continuing: [State] = []
        for element in elements {
            var next = state
            if assignPattern(target, value: element, declaring: declaring, state: &next, context: context) {
                continuing.append(next)
            }
            flushThrows()
        }
        guard !continuing.isEmpty else { return false }
        state = joined(continuing)
        return true
    }

    private mutating func assignPattern(
        _ target: SyntaxNode, value: PatternValue, declaring: Bool, state: inout State, context: Context
    ) -> Bool {
        switch target.kind {
        case "identifier", "shorthand_property_identifier_pattern":
            guard let location = lexicalLocation(of: target) else {
                recordPossibleThrow(in: &state)
                return true
            }
            let write = Mutation(location: location, hint: value.hint, callback: value.callback, site: target.id)
            return writeBinding(write, declaring: declaring, state: &state, context: context)
        case "array_pattern":
            guard canExtract(from: value, needsIterator: value.elements == nil, state: &state) else { return false }
            return assignArrayMembers(
                target, elements: value.elements, declaring: declaring, state: &state, context: context
            )
        case "object_pattern":
            guard canExtract(from: value, state: &state) else { return false }
            return target.children.lazy.filter(Self.isOperand).allSatisfy {
                assignObjectMember($0, from: value, declaring: declaring, state: &state, context: context)
            }
        case "assignment_pattern", "object_assignment_pattern":
            guard let left = target.firstChild(fieldName: "left"), let right = target.firstChild(fieldName: "right")
            else { return true }
            return assignDefault(
                left,
                initializer: right,
                value: value,
                declaring: declaring,
                state: &state,
                context: context
            )
        case "rest_pattern":
            guard let binding = target.children.first(where: Self.isOperand) else { return true }
            return assignPattern(binding, value: .unknown, declaring: declaring, state: &state, context: context)
        default:
            guard visit(target, state: &state, context: context) else { return false }
            recordPossibleThrow(in: &state)
            return true
        }
    }

    private mutating func canExtract(
        from source: PatternValue, needsIterator: Bool = false, state: inout State
    ) -> Bool {
        switch source.presence {
        case .null, .undefined:
            stop(Path(exit: .thrown, state: state))
            return false
        case .unknown:
            recordPossibleThrow(in: &state)
        case .defined:
            if needsIterator {
                recordPossibleThrow(in: &state)
            }
        }
        return true
    }

    private mutating func assignArrayMembers(
        _ target: SyntaxNode, elements: [PatternValue]?, declaring: Bool, state: inout State, context: Context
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
                if !assignPattern(child, value: element, declaring: declaring, state: &state, context: context) {
                    return false
                }
            }
        }
        return true
    }

    private mutating func assignDefault(
        _ left: SyntaxNode,
        initializer right: SyntaxNode,
        value: PatternValue,
        declaring: Bool,
        state: inout State,
        context: Context
    ) -> Bool {
        if value.presence == .undefined {
            guard let fallback = evaluatePatternValue(right, state: &state, context: context) else { return false }
            return assignPattern(left, value: fallback, declaring: declaring, state: &state, context: context)
        }
        if value.presence != .unknown {
            return assignPattern(left, value: value, declaring: declaring, state: &state, context: context)
        }
        flushThrows()
        var defaulted = state
        if let fallback = evaluatePatternValue(right, state: &defaulted, context: context),
           assignPattern(left, value: fallback, declaring: declaring, state: &defaulted, context: context)
        {
            flushThrows()
            if assignPattern(left, value: value, declaring: declaring, state: &state, context: context) {
                flushThrows()
                state = joined([state, defaulted])
            } else {
                state = defaulted
            }
            return true
        }
        flushThrows()
        state.uninterrupted = false
        return assignPattern(left, value: value, declaring: declaring, state: &state, context: context)
    }

    private mutating func assignObjectMember(
        _ child: SyntaxNode, from source: PatternValue, declaring: Bool, state: inout State, context: Context
    ) -> Bool {
        let pair = child.kind == "pair_pattern"
        let keyNode = pair ? child.firstChild(fieldName: "key") :
            child.kind == "object_assignment_pattern" ? child.firstChild(fieldName: "left") : child
        if let keyNode, keyNode.kind == "computed_property_name", !visit(keyNode, state: &state, context: context) {
            return false
        }
        let key = keyNode.flatMap { node in
            if node.kind == "computed_property_name",
               let expression = node.children.first(where: Self.isOperand),
               let result = ScriptReceiverFlow.resultOperand(in: expression), result.kind == "string"
            {
                return Self.simplePropertyName(result)
            }
            return Self.simplePropertyName(node)
        }
        if source.fields == nil || key == nil {
            recordPossibleThrow(in: &state)
        }
        // Missing own properties can still be inherited.
        let value = key.flatMap { source.fields?[$0] } ?? .unknown
        let target = pair ? child.firstChild(fieldName: "value") : child
        return target.map {
            assignPattern($0, value: value, declaring: declaring, state: &state, context: context)
        } ?? true
    }

    mutating func evaluatePatternValue(
        _ node: SyntaxNode,
        state: inout State,
        context: Context,
        evaluating: Bool = true,
        observed: (SyntaxNode) -> ScriptCallbackValue? = { _ in nil }
    ) -> PatternValue? {
        guard let value = ScriptReceiverFlow.callbackOperand(node) else { return .unknown }
        if value.kind == "sequence_expression" {
            return evaluateSequence(value, state: &state, context: context, evaluating: evaluating, observed: observed)
        }
        if value.kind == "array", !value.children.contains(where: { $0.kind == "spread_element" }) {
            return evaluateArray(value, state: &state, context: context, evaluating: evaluating, observed: observed)
        }
        if let fields = Self.ownDataProperties(value) {
            return evaluateObject(fields, state: &state, context: context, evaluating: evaluating, observed: observed)
        }
        guard !evaluating || visit(value, state: &state, context: context) else { return nil }
        let callback = observed(value) ?? flow.callbackValue(of: value) { capture($0, in: state) }
        return argumentValue(value, callback: callback)
    }

    private mutating func evaluateSequence(
        _ sequence: SyntaxNode,
        state: inout State,
        context: Context,
        evaluating: Bool,
        observed: (SyntaxNode) -> ScriptCallbackValue?
    ) -> PatternValue? {
        guard consumeVisit() else { return nil }
        let operands = sequence.children.filter(Self.isOperand)
        for prefix in operands.dropLast() where evaluating && !visit(prefix, state: &state, context: context) {
            return nil
        }
        guard let last = operands.last else { return .unknown }
        return evaluatePatternValue(last, state: &state, context: context, evaluating: evaluating, observed: observed)
    }

    private mutating func evaluateObject(
        _ fields: [(String, SyntaxNode)],
        state: inout State,
        context: Context,
        evaluating: Bool,
        observed: (SyntaxNode) -> ScriptCallbackValue?
    ) -> PatternValue? {
        guard consumeVisit() else { return nil }
        var members: [String: PatternValue] = [:]
        for (name, expression) in fields {
            guard let field = evaluatePatternValue(
                expression,
                state: &state,
                context: context,
                evaluating: evaluating,
                observed: observed
            )
            else { return nil }
            members[name] = field
        }
        return PatternValue(
            callback: .init(truth: .truthy), hint: ReceiverTypeHint(), presence: .defined, fields: members
        )
    }

    private func argumentValue(_ operand: SyntaxNode, callback: ScriptCallbackValue) -> PatternValue {
        let value = ScriptReceiverFlow.resultOperand(in: operand) ?? operand
        let presence = patternPresence(of: value, truth: callback.truth)
        return presence == .undefined ? .undefined
            : PatternValue(callback: callback, hint: flow.literal(value), presence: presence)
    }

    private func patternPresence(of value: SyntaxNode, truth: ScriptCallbackValue.Truth) -> PatternPresence {
        switch value.kind {
        case "unary_expression" where value.firstChild(fieldName: "operator")?.kind == "void":
            .undefined
        case "identifier", "undefined":
            value.text == "undefined" && !flow.fileNames.contains("undefined") && lexicalLocation(of: value) == nil
                ? .undefined : certainty(of: truth)
        case "null":
            .null
        case "number", "string", "template_string", "true", "false", "regex", "array", "object":
            .defined
        default:
            certainty(of: truth)
        }
    }

    private func certainty(of truth: ScriptCallbackValue.Truth) -> PatternPresence {
        truth == .truthy || truth == .falsy ? .defined : .unknown
    }

    private mutating func evaluateArray(
        _ array: SyntaxNode,
        state: inout State,
        context: Context,
        evaluating: Bool,
        observed: (SyntaxNode) -> ScriptCallbackValue?
    ) -> PatternValue? {
        guard consumeVisit() else { return nil }
        var elements: [PatternValue] = []
        var element: PatternValue?
        for child in array.children {
            if child.kind == "," {
                elements.append(element ?? .undefined)
                element = nil
            } else if Self.isOperand(child) {
                guard let evaluated = evaluatePatternValue(
                    child,
                    state: &state,
                    context: context,
                    evaluating: evaluating,
                    observed: observed
                )
                else { return nil }
                element = evaluated
            }
        }
        if let element {
            elements.append(element)
        }
        return PatternValue(
            callback: .init(truth: .truthy), hint: ReceiverTypeHint(), presence: .defined, elements: elements
        )
    }

    /// Leaves whose values form the snapshot, excluding sequence operands that only have effects.
    static func patternValueLeaves(of node: SyntaxNode) -> Set<StableID> {
        var pending = [node]
        var leaves: Set<StableID> = []
        while let expression = pending.popLast(), let value = ScriptReceiverFlow.callbackOperand(expression) {
            if value.kind == "sequence_expression" {
                if let result = value.children.last(where: Self.isOperand) {
                    pending.append(result)
                }
            } else if value.kind == "array", !value.children.contains(where: { $0.kind == "spread_element" }) {
                pending.append(contentsOf: value.children.filter(Self.isOperand))
            } else if let fields = ownDataProperties(value) {
                pending.append(contentsOf: fields.map(\.1))
            } else {
                leaves.insert(value.id)
            }
        }
        return leaves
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
        case "string" where node.text.count >= 2 && !node.text.contains("\\"):
            String(node.text.dropFirst().dropLast())
        default:
            nil
        }
    }
}
