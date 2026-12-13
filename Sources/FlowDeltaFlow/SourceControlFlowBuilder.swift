import FlowDeltaCore
import FlowDeltaParse
import Foundation
#if canImport(OSLog)
    import OSLog
#endif

public struct SourceControlFlowBuilder: Sendable {
    private static let logger = Logger(subsystem: "com.hbmartin.FlowDelta", category: "Flow")

    public init() {}

    public func build(
        for entity: SourceEntity,
        language: SourceLanguage,
        limits: AnalysisLimits = .default
    ) throws -> ControlFlowGraph {
        try build(for: entity, language: language, limits: limits, rustFacts: nil)
    }

    package func build(
        for entity: SourceEntity, language: SourceLanguage, limits: AnalysisLimits, rustFacts: RustModules.FileFacts?
    ) throws -> ControlFlowGraph {
        if language == .swift {
            return try SwiftControlFlowBuilder().build(for: entity, limits: limits)
        }
        var builder = GenericControlFlowBuilder(
            entity: entity,
            profile: LanguageProfile.profile(for: language),
            limits: limits,
            rustFacts: rustFacts
        )
        let graph = try builder.build()
        Self.logger.debug(
            "Built \(language.displayName, privacy: .public) CFG for \(entity.qualifiedName, privacy: .public): \(graph.nodes.count) nodes, \(graph.edges.count) edges"
        )
        return graph
    }
}

struct GenericPendingExit {
    let nodeID: StableID
    let edgeKind: FlowEdgeKind
    let label: String?

    static func open(_ id: StableID) -> GenericPendingExit {
        GenericPendingExit(nodeID: id, edgeKind: .fallthrough, label: nil)
    }
}

struct GenericFlowContext {
    var breakTarget: GenericTransferTarget?
    var continueTarget: GenericTransferTarget?
    var errorTarget: GenericTransferTarget
    var finalizers: [SyntaxNode] = []
    /// The targets of a labeled `break` and `continue`, such as Rust's `break 'outer`, by label.
    var labeledLoops: [String: (breakTarget: GenericTransferTarget, continueTarget: GenericTransferTarget?)] = [:]
}

struct GenericTransferTarget {
    let nodeID: StableID
    let finalizerDepth: Int
}

/// The nodes the generic builder synthesizes. A raw value is part of its node's ID; `synthesis` is its role in the
/// shared vocabulary.
enum SyntheticFlowRole: String {
    case loopExit = "after-loop"
    case switchExit = "switch-exit"
    case tryEntry = "try-entry"
    case tryExit = "try-exit"
    case catchDispatch = "catch-dispatch"
    case nextExceptionGroup = "next-exception-group"
    case labeledBlockExit = "labeled-block-exit"

    var synthesis: String {
        switch self {
        case .loopExit: FlowNodeSynthesis.loopExit
        case .switchExit: FlowNodeSynthesis.switchJoin
        case .tryEntry: FlowNodeSynthesis.tryEntry
        case .tryExit: FlowNodeSynthesis.tryJoin
        case .catchDispatch: FlowNodeSynthesis.catchDispatch
        case .nextExceptionGroup: FlowNodeSynthesis.exceptionGroupGate
        case .labeledBlockExit: FlowNodeSynthesis.doJoin
        }
    }

    func nodeID(entity: StableID, syntax: StableID) -> StableID {
        StableID(namespace: "flow", components: [entity.rawValue, syntax.rawValue, rawValue])
    }
}

struct GenericControlFlowBuilder {
    let entity: SourceEntity
    let profile: LanguageProfile
    let limits: AnalysisLimits
    let entryID: StableID
    let exitID: StableID
    let errorExitID: StableID
    let rustFacts: RustModules.FileFacts?
    var nodes: [FlowNode] = []
    var edges: [FlowEdge] = []
    var sourceOrder = 0
    var regions = FlowRegionRecorder()

    init(
        entity: SourceEntity,
        profile: LanguageProfile,
        limits: AnalysisLimits,
        rustFacts: RustModules.FileFacts? = nil
    ) {
        self.entity = entity
        self.profile = profile
        self.limits = limits
        self.rustFacts = rustFacts
        entryID = StableID(namespace: "flow", components: [entity.id.rawValue, "entry"])
        exitID = StableID(namespace: "flow", components: [entity.id.rawValue, "exit"])
        errorExitID = StableID(namespace: "flow", components: [entity.id.rawValue, "error-exit"])
    }

    mutating func build() throws -> ControlFlowGraph {
        try appendNode(FlowNode(id: entryID, kind: .entry, label: "Entry", sourceOrder: nextOrder()))
        try appendNode(FlowNode(id: exitID, kind: .exit, label: "Exit", sourceOrder: Int.max - 1))
        try appendNode(FlowNode(id: errorExitID, kind: .errorExit, label: "Error Exit", sourceOrder: Int.max))
        var context = GenericFlowContext(
            errorTarget: GenericTransferTarget(nodeID: errorExitID, finalizerDepth: 0)
        )
        let open = try lowerSequence(statements(in: entity.body), incoming: [.open(entryID)], context: &context)
        try connect(open, to: exitID)
        let graph = ControlFlowGraph(
            entityID: entity.id,
            nodes: nodes,
            edges: edges,
            entryID: entryID,
            exitID: exitID,
            errorExitID: errorExitID
        )
        return regions.recording(into: graph, nodes: nodes)
    }

    mutating func lowerSequence(
        _ sequence: [SyntaxNode],
        incoming: [GenericPendingExit],
        context: inout GenericFlowContext
    ) throws -> [GenericPendingExit] {
        var open = incoming
        for statement in sequence where !open.isEmpty {
            open = try lower(statement, incoming: open, context: &context)
        }
        return open
    }

    /// Lowers one statement, recording the region a compound statement lowers to.
    mutating func lower(
        _ statement: SyntaxNode,
        incoming: [GenericPendingExit],
        context: inout GenericFlowContext
    ) throws -> [GenericPendingExit] {
        guard let kind = FlowRegionRecorder.kind(of: statement, profile: profile) else {
            return try lowerStatement(statement, incoming: incoming, context: &context)
        }
        regions.begin(kind, owner: statement, firstNode: nodes.count)
        defer { regions.end(nextNode: nodes.count) }
        return try lowerStatement(statement, incoming: incoming, context: &context)
    }

    private mutating func lowerStatement(
        _ statement: SyntaxNode,
        incoming: [GenericPendingExit],
        context: inout GenericFlowContext
    ) throws -> [GenericPendingExit] {
        if let construct = wrappedConstruct(of: statement) {
            return try lower(construct, incoming: incoming, context: &context)
        }
        if let exits = try lowerDivergingOrGuard(statement, incoming: incoming, context: &context) {
            return exits
        }
        if profile.conditionKinds.contains(statement.kind) {
            return try lowerCondition(statement, incoming: incoming, context: context)
        }
        if profile.loopKinds.contains(statement.kind) {
            return try lowerLoop(statement, incoming: incoming, context: context)
        }
        if profile.switchKinds.contains(statement.kind) {
            return try lowerSwitch(statement, incoming: incoming, context: context)
        }
        if profile.tryKinds.contains(statement.kind) {
            return try lowerTry(statement, incoming: incoming, context: context)
        }
        if profile.returnKinds.contains(statement.kind) {
            return try lowerTransfer(
                statement,
                incoming: incoming,
                target: GenericTransferTarget(nodeID: exitID, finalizerDepth: 0),
                kind: .returnFlow,
                context: context
            )
        }
        if profile.throwKinds.contains(statement.kind) {
            return try lowerTransfer(
                statement,
                incoming: incoming,
                target: context.errorTarget,
                kind: .throwFlow,
                context: context
            )
        }
        if profile.breakKinds.contains(statement.kind) {
            return try lowerTransfer(
                statement,
                incoming: incoming,
                target: labeledTarget(of: statement, in: context)?.breakTarget ?? context.breakTarget,
                kind: .breakFlow,
                context: context
            )
        }
        if profile.continueKinds.contains(statement.kind) {
            return try lowerTransfer(
                statement,
                incoming: incoming,
                target: labeledTarget(of: statement, in: context)?.continueTarget ?? context.continueTarget,
                kind: .continueFlow,
                context: context
            )
        }
        if profile.statementContainers.contains(statement.kind) {
            return try lowerBranch(statement, incoming: incoming, context: &context)
        }
        let node = try sourceNode(statement, kind: .basicBlock, label: compact(statement.text))
        try connect(incoming, to: node.id)
        try appendEarlyExit(from: node.id, in: statement, context: context)
        return [.open(node.id)]
    }

    mutating func lowerCondition(
        _ statement: SyntaxNode,
        incoming: [GenericPendingExit],
        context: GenericFlowContext
    ) throws -> [GenericPendingExit] {
        if profile.language == .rust, let chain = statement.firstChild(fieldName: "condition"),
           chain.kind == "let_chain"
        {
            let exits = try lowerRustCondition(chain, incoming: incoming, context: context)
            var thenContext = context
            var elseContext = context
            let success = try lowerBranch(
                statement.firstChild(fieldName: "consequence"), incoming: [exits.success], context: &thenContext
            )
            let failure = try lowerBranch(
                statement.firstChild(fieldName: "alternative"), incoming: exits.failures, context: &elseContext
            )
            return success + failure
        }
        let arm = try lowerConditionArm(statement, incoming: incoming, context: context)
        if profile.language == .python, statement.kind == "if_statement" {
            return try lowerPythonAlternatives(
                statement.children.filter { $0.fieldName == "alternative" },
                after: arm,
                context: context
            )
        }
        let consequence = statement.firstChild(fieldName: "consequence")
            ?? statement.firstChild(fieldName: "body")
            ?? statement.children.first { profile.statementContainers.contains($0.kind) }
        let alternative = statement.firstChild(fieldName: "alternative")
            ?? statement.children.drop(while: { $0.id != consequence?.id }).dropFirst().first {
                profile.statementContainers.contains($0.kind) || profile.conditionKinds.contains($0.kind)
            }
        var elseContext = context
        return try arm.exits + lowerBranch(alternative, incoming: [arm.next], context: &elseContext)
    }

    private mutating func lowerConditionArm(
        _ statement: SyntaxNode,
        incoming: [GenericPendingExit],
        context: GenericFlowContext
    ) throws -> (exits: [GenericPendingExit], next: GenericPendingExit) {
        let conditionSyntax = statement.firstChild(fieldName: "condition")
            ?? statement.firstChild(fieldName: "predicate")
            ?? statement.children.first { !$0.isNamed || !profile.statementContainers.contains($0.kind) }
        let keyword = statement.kind == "elif_clause" ? "elif" : "if"
        let condition = try headerNode(statement, anchor: conditionSyntax, kind: .condition) { header, _ in
            "\(keyword) \(header)"
        }
        try connect(incoming, to: condition.id)
        try appendEarlyExit(from: condition.id, in: statement.firstChild(fieldName: "condition"), context: context)
        let consequence = statement.firstChild(fieldName: "consequence")
            ?? statement.firstChild(fieldName: "body")
            ?? statement.children.first { profile.statementContainers.contains($0.kind) }
        var thenContext = context
        let thenExits = try lowerBranch(
            consequence,
            incoming: [GenericPendingExit(nodeID: condition.id, edgeKind: .conditionTrue, label: "true")],
            context: &thenContext
        )
        return (thenExits, GenericPendingExit(nodeID: condition.id, edgeKind: .conditionFalse, label: "false"))
    }

    private mutating func lowerPythonAlternatives(
        _ alternatives: [SyntaxNode],
        after arm: (exits: [GenericPendingExit], next: GenericPendingExit),
        context: GenericFlowContext
    ) throws -> [GenericPendingExit] {
        var exits = arm.exits
        var next = arm.next
        for alternative in alternatives {
            if alternative.kind == "elif_clause" {
                let arm = try lowerConditionArm(alternative, incoming: [next], context: context)
                exits += arm.exits
                next = arm.next
            } else {
                var elseContext = context
                return try exits + lowerSequence(statements(in: alternative), incoming: [next], context: &elseContext)
            }
        }
        return exits + [next]
    }

    mutating func lowerLoop(
        _ statement: SyntaxNode,
        incoming: [GenericPendingExit],
        context: GenericFlowContext
    ) throws -> [GenericPendingExit] {
        if profile.language == .rust, let chain = statement.firstChild(fieldName: "condition"),
           chain.kind == "let_chain"
        {
            return try lowerRustWhileChain(statement, condition: chain, incoming: incoming, context: context)
        }
        let header = loopHeader(of: statement)
        let condition = try headerNode(statement, kind: .condition, ranges: header.ranges) { _, _ in header.label }
        try connect(incoming, to: condition.id)
        try appendEarlyExit(
            from: condition.id,
            in: statement.firstChild(fieldName: "value") ?? statement.firstChild(fieldName: "condition"),
            context: context
        )
        let afterID = SyntheticFlowRole.loopExit.nodeID(entity: entity.id, syntax: statement.id)
        let body = statement.firstChild(fieldName: "body")
            ?? statement.children.first { profile.statementContainers.contains($0.kind) }
        var loopContext = context
        let breakTarget = GenericTransferTarget(nodeID: afterID, finalizerDepth: context.finalizers.count)
        let continueTarget = GenericTransferTarget(nodeID: condition.id, finalizerDepth: context.finalizers.count)
        loopContext.breakTarget = breakTarget
        loopContext.continueTarget = continueTarget
        if profile.labeledLoops, let label = statement.children.first(where: { $0.kind == "label" }) {
            loopContext.labeledLoops[label.text] = (breakTarget, continueTarget)
        }
        let bodyExits = try lowerBranch(
            body,
            incoming: [GenericPendingExit(nodeID: condition.id, edgeKind: .conditionTrue, label: "body")],
            context: &loopContext
        )
        for bodyExit in bodyExits {
            try appendEdge(source: bodyExit.nodeID, target: condition.id, kind: .loopBack, label: "next")
        }
        // The join keeps the loop's range so a review can navigate to it, but it runs none of the loop.
        let after = try syntheticNode(
            role: .loopExit,
            near: statement,
            label: "after loop",
            ranges: [statement.range]
        )
        // A Rust `loop` has no condition: only a `break` leaves it.
        if statement.kind != "loop_expression" {
            try appendEdge(source: condition.id, target: after.id, kind: .conditionFalse, label: "done")
        }
        return [.open(after.id)]
    }

    private func loopHeader(of statement: SyntaxNode) -> (label: String, ranges: [SourceRange]) {
        let segments = statement.flowLoopHeaderSource(in: profile)
        let ranges = segments.map(\.range)
        let isDoWhile = statement.kind == "do_statement"
        var header = segments.map(\.text).joined(separator: isDoWhile ? " … " : " ")
        if (profile.language == .python && header.last == ":") || (isDoWhile && header.last == ";") {
            header.removeLast()
        }
        let isBare = profile.language == .go && header == "for" || profile.labeledLoops && header == "loop"
        let label = isBare ? "" : compact(header)
        // A do/while jumps to its trailing condition when the review highlights the header.
        return (label.isEmpty ? "loop" : "loop \(label)", isDoWhile ? Array(ranges.reversed()) : ranges)
    }

    mutating func lowerSwitch(
        _ statement: SyntaxNode,
        incoming: [GenericPendingExit],
        context: GenericFlowContext
    ) throws -> [GenericPendingExit] {
        let subject = statement.firstChild(fieldName: "value")
            ?? statement.firstChild(fieldName: "condition")
            ?? statement.firstChild(fieldName: "subject")
        let keyword = profile.language == .rust ? "match" : "switch"
        let decision = try headerNode(statement, anchor: subject, kind: .condition) { header, roots in
            // A switch without a subject, such as Go's `select` or a bare `switch`, is named by its keyword.
            FlowHeaderSyntax.isKeywordOnly(roots) ? header : "\(keyword) \(header)"
        }
        try connect(incoming, to: decision.id)
        try appendEarlyExit(from: decision.id, in: subject, context: context)
        let join = try syntheticNode(role: .switchExit, near: statement, label: "after switch")
        let cases = directSwitchCases(in: statement)
        guard !cases.isEmpty else {
            try appendEdge(source: decision.id, target: join.id, kind: .conditionFalse, label: "no cases")
            return [.open(join.id)]
        }
        if profile.language == .rust {
            return try lowerRustArms(cases, from: decision, to: join, context: context)
        }
        let hasDefault = profile.exhaustiveSwitches || cases.contains { branch in
            branch.kind == "switch_default" || branch.kind == "default_clause"
                || branch.text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("default")
        }
        if !hasDefault {
            try appendEdge(source: decision.id, target: join.id, kind: .conditionFalse, label: "no match")
        }
        var caseNodes: [FlowNode] = []
        for branch in cases {
            let label = compact(branch.flowCaseSourceHeader)
            let caseNode = try headerNode(branch, kind: .switchCase) { _, _ in label }
            caseNodes.append(caseNode)
            try appendEdge(
                source: decision.id,
                target: caseNode.id,
                kind: .switchCase,
                label: branch.flowCaseLabel(rules: profile.noise)
            )
        }
        for (index, branch) in cases.enumerated() {
            var branchContext = context
            if profile.switchCapturesBreak {
                branchContext.breakTarget = GenericTransferTarget(
                    nodeID: join.id,
                    finalizerDepth: context.finalizers.count
                )
            }
            let exits = try lowerSequence(
                switchStatements(in: branch),
                incoming: [.open(caseNodes[index].id)],
                context: &branchContext
            )
            let explicitFallthrough = profile.language == .go
                && branch.descendants.contains { $0.kind == "fallthrough_statement" }
            let implicitFallthrough = profile.language == .javascript || profile.language == .typescript
            let flowsToNext = index + 1 < caseNodes.count && (explicitFallthrough || implicitFallthrough)
            let target = flowsToNext ? caseNodes[index + 1].id : join.id
            for exit in exits {
                try appendEdge(
                    source: exit.nodeID,
                    target: target,
                    kind: .fallthrough,
                    label: flowsToNext ? "fallthrough" : nil
                )
            }
        }
        return [.open(join.id)]
    }

    mutating func lowerTransfer(
        _ statement: SyntaxNode,
        incoming: [GenericPendingExit],
        target: GenericTransferTarget?,
        kind: FlowEdgeKind,
        context: GenericFlowContext
    ) throws -> [GenericPendingExit] {
        let node = try sourceNode(statement, kind: .basicBlock, label: compact(statement.text))
        try connect(incoming, to: node.id)
        try appendEarlyExit(from: node.id, in: statement, context: context)
        if let target {
            let finalizers = Array(context.finalizers.dropFirst(target.finalizerDepth))
            let finalized = try appendFinalizerExecutions(
                to: [.open(node.id)],
                finalizers: finalizers,
                reason: kind.rawValue
            )
            for exit in finalized {
                try appendEdge(source: exit.nodeID, target: target.nodeID, kind: kind, label: nil)
            }
            return []
        }
        return [.open(node.id)]
    }

    mutating func lowerFinally(
        _ finalizer: SyntaxNode?,
        incoming: [GenericPendingExit],
        context: GenericFlowContext
    ) throws -> [GenericPendingExit] {
        guard let finalizer, !incoming.isEmpty else { return incoming }
        // The clause's statements follow as their own nodes, so this entry runs none of them.
        let node = FlowNode(
            id: StableID(
                namespace: "flow",
                components: [entity.id.rawValue, finalizer.id.rawValue, FlowNodeKind.deferBlock.rawValue]
            ),
            kind: .deferBlock,
            label: "finally",
            sourceRanges: [finalizer.range],
            sourceOrder: nextOrder(),
            synthesis: FlowNodeSynthesis(role: FlowNodeSynthesis.finallyEntry, ownerSyntaxID: finalizer.id)
        )
        try appendNode(node)
        let deferred = incoming.map {
            GenericPendingExit(nodeID: $0.nodeID, edgeKind: .deferredFlow, label: "finally")
        }
        try connect(deferred, to: node.id)
        var finalContext = context
        return try lowerSequence(
            statements(in: finalizer),
            incoming: [.open(node.id)],
            context: &finalContext
        )
    }

    mutating func appendFinalizerExecutions(
        to exits: [GenericPendingExit],
        finalizers: [SyntaxNode],
        reason: String
    ) throws -> [GenericPendingExit] {
        guard !finalizers.isEmpty else { return exits }
        var result: [GenericPendingExit] = []
        for pending in exits {
            var previous = pending
            for finalizer in finalizers.reversed() {
                let id = StableID(
                    namespace: "flow",
                    components: [entity.id.rawValue, finalizer.id.rawValue, reason, previous.nodeID.rawValue]
                )
                let node = FlowNode(
                    id: id,
                    kind: .deferBlock,
                    label: "finally \(compact(finalizer.text))",
                    sourceRanges: [finalizer.range],
                    syntaxIDs: [finalizer.id],
                    sourceOrder: nextOrder(),
                    synthesis: FlowNodeSynthesis(role: FlowNodeSynthesis.deferCopy, ownerSyntaxID: finalizer.id)
                )
                try appendNode(node)
                try appendEdge(
                    source: previous.nodeID,
                    target: node.id,
                    kind: .deferredFlow,
                    label: reason
                )
                previous = .open(node.id)
            }
            result.append(previous)
        }
        return result
    }

    mutating func lowerBranch(
        _ node: SyntaxNode?,
        incoming: [GenericPendingExit],
        context: inout GenericFlowContext
    ) throws -> [GenericPendingExit] {
        guard let node else { return incoming }
        if profile.elseClauseKinds.contains(node.kind) {
            let body = node.children.first { $0.isNamed && !isComment($0) }
            return try lowerBranch(body, incoming: incoming, context: &context)
        }
        if profile.statementContainers.contains(node.kind) {
            if profile.language == .rust, let label = node.children.first(where: { $0.kind == "label" }) {
                let join = try syntheticNode(role: .labeledBlockExit, near: node, label: "after block")
                var block = context
                block.labeledLoops[label.text] = (GenericTransferTarget(
                    nodeID: join.id, finalizerDepth: context.finalizers.count
                ), nil)
                let exits = try lowerSequence(statements(in: node), incoming: incoming, context: &block)
                try connect(exits, to: join.id)
                return [.open(join.id)]
            }
            return try lowerSequence(statements(in: node), incoming: incoming, context: &context)
        }
        return try lower(node, incoming: incoming, context: &context)
    }

    func statements(in node: SyntaxNode) -> [SyntaxNode] {
        let candidates = profile.statementContainers.contains(node.kind)
            ? node.children
            : node.children.first(where: { profile.statementContainers.contains($0.kind) })?.children ?? node.children
        return candidates.filter { child in
            child
                .isNamed && !isComment(child) && !isAttribute(child) &&
                !(profile.language == .rust && child.kind == "label")
        }
    }

    func isComment(_ node: SyntaxNode) -> Bool {
        profile.noise.commentKinds.contains(node.kind) || node.kind == "line_comment" || node.kind == "block_comment"
    }
}
