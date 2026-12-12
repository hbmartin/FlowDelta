/// Iterator references travel with values. Progress belongs to the creation site so aliases share it.
enum ScriptIteratorFact: Hashable, Sendable {
    struct Reference: Hashable, Sendable {
        let creation: StableID
        let callable: StableID
        var callers: [StableID] = []

        var identity: String {
            (callers + [creation, callable]).map(\.rawValue).joined(separator: ":")
        }
    }

    struct Frame: Hashable, Sendable {
        let statement: Int
        let suspension: ScriptInvocationEffects.Suspension?
        let values: [ScriptReceiverFlow.Location: ScriptCallbackValue]
        let hints: [ScriptReceiverFlow.Location: ReceiverTypeHint]
        let initialized: Set<ScriptReceiverFlow.Location>
        let maybeInitialized: Set<ScriptReceiverFlow.Location>
        private init(
            statement: Int,
            suspension: ScriptInvocationEffects.Suspension?,
            values: [ScriptReceiverFlow.Location: ScriptCallbackValue],
            hints: [ScriptReceiverFlow.Location: ReceiverTypeHint],
            initialized: Set<ScriptReceiverFlow.Location>,
            maybeInitialized: Set<ScriptReceiverFlow.Location>
        ) {
            self.statement = statement
            self.suspension = suspension
            self.values = values
            self.hints = hints
            self.initialized = initialized
            self.maybeInitialized = maybeInitialized
        }

        init(
            statement: Int,
            scope: Range<Int>,
            state: ScriptInvocationEffects.State,
            suspension: ScriptInvocationEffects.Suspension? = nil
        ) {
            self.statement = statement
            self.suspension = suspension
            values = state.values.filter { scope.contains($0.key.scope.lowerBound) }
            hints = state.receiverHints.filter { scope.contains($0.key.scope.lowerBound) }
            initialized = state.initialized.filter { scope.contains($0.scope.lowerBound) }
            maybeInitialized = state.maybeInitialized.filter { scope.contains($0.scope.lowerBound) }
        }

        func joined(with other: Self) -> Self {
            var all = values.merging(other.values) { $0.joined(with: $1) }
            for location in all.keys where values[location] == nil || other.values[location] == nil {
                all[location] = all[location]?.joined(with: .init())
            }
            var mergedHints: [ScriptReceiverFlow.Location: ReceiverTypeHint] = [:]
            for location in Set(hints.keys).union(other.hints.keys) {
                mergedHints[location] = hints[location] == other.hints[location] ? hints[location] : .init()
            }
            return Self(
                statement: min(statement, other.statement),
                suspension: suspension == other.suspension ? suspension : nil,
                values: all,
                hints: mergedHints,
                initialized: initialized.intersection(other.initialized),
                maybeInitialized: maybeInitialized.union(other.maybeInitialized)
            )
        }
    }

    enum ControlRequest: Hashable, Sendable {
        case returning([ScriptInvocationEffects.Settlement])
        case throwing
    }

    enum StartedControl: Hashable, Sendable {
        case suspended(Frame)
        case finished(ScriptInvocationEffects.Exit)
    }

    enum QueuedRequest: Hashable, Sendable {
        case advance
        case control(ControlRequest)
        case startedControl([StartedControl])
    }

    struct Pending: Hashable, Sendable {
        let frame: Frame
        let site: ScriptInvocationEffects.Suspension?
        var origin: StableID?
        var firstRequest = 0
        var canStart = false
        var queued = 0
        /// Later requests ran out of precise queue slots. Their effects are kept separately from admitted ordinals.
        var hasOverflow = false
        var delayed = ScriptIteratorDeferredWrites()
        /// The caller has crossed an await since this request started, so it may already have settled.
        var mayHaveSettled = false
        /// Ordinary advances use a compact count. Once a control request is queued, later work keeps its order.
        var tail: [QueuedRequest] = []
        // The position before the tail when the compact prefix is empty. This position is never pending.
        var beforeTail: Progress?
        var ordinaryRequests: Int {
            beforeTail == nil ? queued + 1 : 0
        }

        var requestCount: Int {
            ordinaryRequests + tail.count
        }

        var lastRequest: Int {
            firstRequest + requestCount - 1
        }

        mutating func enqueueAdvance(limit: Int) {
            if tail.isEmpty {
                queued = min(queued + 1, limit)
            } else if tail.count < limit {
                tail.append(.advance)
            }
        }

        var yieldedAt: Int?
        var preview: ScriptIteratorPreviews.Cursor?
        /// An unknown position before the tail, such as an escaped iterator's, may still write before the queue runs.
        var deferred: Set<ScriptReceiverFlow.Mutation> {
            delayed.writes.union(beforeTail?.deferred ?? [])
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.queued == rhs.queued && lhs.hasOverflow == rhs.hasOverflow && lhs.origin == rhs.origin && lhs
                .firstRequest == rhs.firstRequest
                && lhs.canStart == rhs.canStart && lhs.yieldedAt == rhs.yieldedAt
                && lhs.site == rhs.site && lhs.frame == rhs.frame
                && lhs.delayed == rhs.delayed && lhs.mayHaveSettled == rhs.mayHaveSettled
                && lhs.tail == rhs.tail && lhs.beforeTail == rhs.beforeTail
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(queued)
            hasher.combine(hasOverflow)
            hasher.combine(origin)
            hasher.combine(firstRequest)
            hasher.combine(canStart)
            hasher.combine(site)
            hasher.combine(frame)
            hasher.combine(mayHaveSettled)
            hasher.combine(tail)
            hasher.combine(beforeTail)
            hasher.combine(yieldedAt)
        }
    }

    struct Completion: Hashable, Sendable {
        let origin: StableID
        let terminalRequest: Int
        let lastAdmitted: Int
        let exit: ScriptInvocationEffects.Exit

        func outcome(for request: ScriptInvocationEffects.IteratorRequest) -> ScriptInvocationEffects.Exit? {
            guard origin == request.origin, (terminalRequest ... lastAdmitted).contains(request.number) else {
                return nil
            }
            return exit == .blocked || terminalRequest == request.number ? exit : .normal
        }
    }

    enum Progress: Hashable, Sendable {
        case ready(Frame)
        indirect case pending(Pending)
        case complete(Completion? = nil)
        case uncertain(Frame?, Set<ScriptReceiverFlow.Mutation>, mayBypassCleanup: Bool = true)

        var mayBypassCleanup: Bool {
            switch self {
            case let .ready(frame): frame.statement == 0 && frame.suspension == nil
            case .complete: true
            case let .uncertain(_, _, mayBypass): mayBypass
            case let .pending(pending): pending.beforeTail?
                .mayBypassCleanup ?? (pending.site == nil && pending.canStart)
            }
        }

        var isReady: Bool {
            if case .ready = self {
                return true
            }
            return false
        }

        /// A close runs no generator code here: the generator has not started, has finished, or waits at a
        /// top-level `yield`, where no cleanup is active. Only an `ordered` body (one with a statement schedule)
        /// pauses between top-level statements; elsewhere a frame without a suspension past statement 0 can be a
        /// drain's mid-body marker.
        func isUnstartedOrComplete(ordered: Bool) -> Bool {
            switch self {
            case .complete: true
            case let .ready(frame): frame.suspension == nil && (frame.statement == 0 || ordered)
            default: false
            }
        }

        /// The queue's first request closes the generator where that runs none of its code, so later requests
        /// find it finished.
        func closesBeforeRunning(ordered: Bool) -> Bool {
            guard case let .pending(pending) = self, pending.ordinaryRequests == 0,
                  pending.beforeTail?.isUnstartedOrComplete(ordered: ordered) == true,
                  case .control = pending.tail.first
            else { return false }
            return true
        }

        var frame: Frame? {
            switch self {
            case let .ready(frame), let .uncertain(frame?, _, _): frame
            case let .pending(pending): pending.frame
            case .complete, .uncertain(nil, _, _): nil
            }
        }

        var deferred: Set<ScriptReceiverFlow.Mutation> {
            switch self {
            case let .pending(pending): pending.deferred
            case let .uncertain(_, writes, _): writes
            case .ready, .complete: []
            }
        }

        func joined(with other: Self?) -> Self {
            if self == other {
                return self
            }
            switch (self, other) {
            case (.complete, .complete):
                return .complete()
            case let (.ready(lhs), .ready(rhs))
                where lhs.statement == rhs.statement && lhs.suspension == rhs.suspension:
                return .ready(lhs.joined(with: rhs))
            case let (.pending(lhs), .pending(rhs))
                where lhs.tail == rhs.tail && lhs.beforeTail == rhs.beforeTail
                && (lhs.tail.isEmpty || lhs.origin == rhs.origin && lhs.firstRequest == rhs.firstRequest
                    && lhs.queued == rhs.queued && lhs.site == rhs.site && lhs.canStart == rhs.canStart
                    && lhs.frame.statement == rhs.frame.statement
                    && lhs.frame.suspension == rhs.frame.suspension):
                // Frames at different pause points join to a frame without one, which would resume at its statement.
                let sameRequest = lhs.site == rhs.site && lhs.frame.statement == rhs.frame.statement
                    && lhs.frame.suspension == rhs.frame.suspension
                    && lhs.queued == rhs.queued && lhs.origin == rhs.origin && lhs.firstRequest == rhs.firstRequest
                    && lhs.canStart == rhs.canStart
                return .pending(Pending(
                    frame: lhs.frame.joined(with: rhs.frame),
                    site: sameRequest ? lhs.site : nil,
                    origin: sameRequest ? lhs.origin : nil,
                    firstRequest: sameRequest ? lhs.firstRequest : 0,
                    canStart: sameRequest && lhs.canStart,
                    queued: max(lhs.queued, rhs.queued),
                    hasOverflow: lhs.hasOverflow || rhs.hasOverflow,
                    delayed: ScriptIteratorDeferredWrites(lhs.delayed.writes.union(rhs.delayed.writes)),
                    mayHaveSettled: lhs.mayHaveSettled || rhs.mayHaveSettled,
                    tail: lhs.tail,
                    beforeTail: lhs.beforeTail,
                    yieldedAt: lhs.yieldedAt == rhs.yieldedAt ? lhs.yieldedAt : nil
                ))
            default:
                break
            }
            let frame = frame.map { lhs in other?.frame.map { lhs.joined(with: $0) } ?? lhs } ?? other?.frame
            return .uncertain(
                frame,
                deferred.union(other?.deferred ?? []),
                mayBypassCleanup: mayBypassCleanup || other?.mayBypassCleanup != false
            )
        }
    }

    case references(Set<Reference>, definite: Bool)
    case progress(Progress)
    case requestOutcome(ScriptInvocationEffects.Exit)
    /// The number the iterator's next request queue starts at. Branches keep the larger one.
    case nextRequest(Int)

    static func joined(_ left: Self?, _ right: Self?) -> Self? {
        if left == right {
            return left
        }
        switch (left, right) {
        case let (.references(lhs, exactLHS), .references(rhs, exactRHS)):
            return .references(lhs.union(rhs), definite: exactLHS && exactRHS)
        case let (.references(references, _), nil), let (nil, .references(references, _)):
            return .references(references, definite: false)
        case let (.progress(lhs), .progress(rhs)):
            return .progress(lhs.joined(with: rhs))
        case let (.nextRequest(lhs), .nextRequest(rhs)):
            return .nextRequest(max(lhs, rhs))
        case let (.nextRequest(number), nil), let (nil, .nextRequest(number)):
            return .nextRequest(number)
        case let (.progress(progress), _), let (_, .progress(progress)):
            return .progress(progress.joined(with: nil))
        default:
            return nil
        }
    }
}

struct ScriptIteratorSchedule {
    struct Statement {
        let node: SyntaxNode
        let yield: Bool
    }

    let statements: [Statement]?
    let supportsProtectedResume: Bool
    /// Some `yield` pauses outside every `finally`, so `return()` there finishes without cleanup.
    private let hasYieldOutsideFinalizer: Bool
    /// Some `yield` pauses outside every handler and `finally`, so `throw()` there finishes without cleanup.
    private let hasYieldOutsideHandler: Bool

    init(body: SyntaxNode, isAsync: Bool = false) {
        statements = Self.orderedStatements(in: body)
        supportsProtectedResume = statements == nil && Self.supportsProtectedResume(body, isAsync: isAsync)
        (hasYieldOutsideFinalizer, hasYieldOutsideHandler) = Self.uncoveredYields(in: body)
    }

    func mayPauseOutsideCleanup(throwing: Bool) -> Bool {
        throwing ? hasYieldOutsideHandler : hasYieldOutsideFinalizer
    }

    private static func uncoveredYields(in body: SyntaxNode) -> (returning: Bool, throwing: Bool) {
        var returning = false
        var throwing = false
        var pending: [(node: SyntaxNode, finalized: Bool, handled: Bool)] = [(body, false, false)]
        while let (node, finalized, handled) = pending.popLast(), !returning || !throwing {
            if ScriptReceiverFlow.callables.contains(node.kind) {
                continue
            }
            if node.kind == "yield_expression" {
                returning = returning || !finalized
                throwing = throwing || !finalized && !handled
            }
            guard node.kind == "try_statement" else {
                pending += node.children.filter(\.isNamed).map { ($0, finalized, handled) }
                continue
            }
            let finalizer = node.firstChild(fieldName: "finalizer")
            let handler = node.firstChild(fieldName: "handler")
            for child in node.children where child.isNamed {
                if child.id == finalizer?.id {
                    pending.append((child, finalized, handled))
                } else if child.id == handler?.id {
                    pending.append((child, finalized || finalizer != nil, handled))
                } else {
                    pending.append((child, finalized || finalizer != nil, handled || handler != nil))
                }
            }
        }
        return (returning, throwing)
    }

    private static let resumableAncestors: Set<String> = [
        "statement_block", "if_statement", "else_clause", "try_statement", "catch_clause", "finally_clause"
    ]

    private static func supportsProtectedResume(_ body: SyntaxNode, isAsync: Bool) -> Bool {
        var hasProtectedYield = false
        var pending: [(SyntaxNode, Bool, Bool, Bool)] = [(body, true, false, false)]
        while let (node, supported, expression, inTry) = pending.popLast() {
            if ScriptReceiverFlow.callables.contains(node.kind) {
                continue
            }
            if node.kind == "yield_expression" || node.kind == "await_expression" {
                guard supported, expression, !node.children.contains(where: { $0.kind == "*" }) else { return false }
                hasProtectedYield = hasProtectedYield || inTry && node.kind == "yield_expression"
            }
            if isAsync, node.kind == "return_statement",
               node.children.contains(where: ScriptInvocationEffects.isOperand),
               !supported
            {
                return false
            }
            if ScriptReceiverFlow.isForAwait(node), !supported {
                return false
            }
            let isStatement = node.kind == "expression_statement"
            let canResume = supported && (isStatement || resumableAncestors.contains(node.kind))
            for child in node.children where ScriptInvocationEffects.isOperand(child) {
                pending.append((child, canResume, isStatement, inTry || node.kind == "try_statement"))
            }
        }
        return hasProtectedYield
    }

    static func canResumeProtectedSite(_ site: ScriptInvocationEffects.Suspension, in body: SyntaxNode) -> Bool {
        var node = body
        while node.range.utf16Range.contains(site.offset) {
            if node.range.start.utf16Offset == site.offset {
                switch site.iteratorKind {
                case .returnValue where node.kind == "return_statement": return true
                case .loopStep where ScriptReceiverFlow.isForAwait(node): return true
                case nil where node.kind == "yield_expression" || node.kind == "await_expression": return true
                default: break
                }
            }
            guard resumableAncestors.contains(node.kind) || node.kind == "expression_statement",
                  let child = node.children.first(where: { $0.isNamed && $0.range.utf16Range.contains(site.offset) })
            else { return false }
            node = child
        }
        return false
    }

    private static func orderedStatements(in body: SyntaxNode) -> [Statement]? {
        var result: [Statement] = []
        for statement in body.children where ScriptInvocationEffects.isOperand(statement) {
            let yield = statement.kind == "expression_statement"
                ? statement.children.first(where: ScriptInvocationEffects.isOperand) : nil
            let boundary = yield?.kind == "yield_expression" && yield?.children.contains { $0.kind == "*" } == false
            var pending = [statement]
            while let part = pending.popLast() {
                if ScriptReceiverFlow.callables.contains(part.kind) {
                    continue
                }
                if part.kind == "yield_expression", !boundary || part.id != yield?.id {
                    return nil
                }
                pending.append(contentsOf: part.children.filter(ScriptInvocationEffects.isOperand))
            }
            result.append(Statement(node: statement, yield: boundary))
        }
        return result
    }
}

extension ScriptReceiverFlow {
    enum IteratorTryEvent {
        case begin(SyntaxNode)
        case enterHandler(SyntaxNode, SyntaxNode, Context)
        case enterFinalizer(SyntaxNode, SyntaxNode, Context)
        case leave(SyntaxNode, Context)
    }

    mutating func applyIteratorTry(_ event: IteratorTryEvent) {
        switch event {
        case let .begin(node):
            if hasAsyncIterators, Self.mayAdvanceIterators(node) {
                var replay = ScriptInvocationEffects(flow: self, node: node, atEntry: true)
                iteratorTries[node.id] = replay.iteratorTryUpdates(for: node)
            }
        case let .enterHandler(node, handler, context):
            if let values = iteratorTries[node.id]?.handler {
                applyIteratorUpdates(values, at: handler.range.start.utf16Offset, in: context)
            }
        case let .enterFinalizer(node, finalizer, context):
            if let values = iteratorTries[node.id]?.finalizer {
                applyIteratorUpdates(values, at: finalizer.range.start.utf16Offset, in: context)
            }
        case let .leave(node, context):
            if let values = iteratorTries.removeValue(forKey: node.id)?.following {
                applyIteratorUpdates(values, at: node.range.end.utf16Offset, in: context)
            }
        }
    }

    private mutating func applyIteratorUpdates(
        _ values: [Location: Value], at offset: Int, in context: Context
    ) {
        for (location, value) in values {
            apply(
                location.name,
                hint: assignedHint(value.hint, to: location),
                callback: value.callback,
                from: offset,
                scope: location.scope,
                in: context
            )
        }
    }

    static func iteratorMethod(in node: SyntaxNode) -> String? {
        guard let callee = node.firstChild(fieldName: "function"), callee.kind == "member_expression",
              let name = callee.firstChild(fieldName: "property")?.text, ["next", "return", "throw"].contains(name)
        else { return nil }
        return name
    }

    static func iteratorReceiver(in node: SyntaxNode) -> SyntaxNode? {
        guard iteratorMethod(in: node) != nil else { return nil }
        return node.firstChild(fieldName: "function")?.firstChild(fieldName: "object")
    }

    /// Iterator facts share the ordinary range and branch joins. These names cannot be written in source.
    private static let iteratorPrefix = "\0iterator:"
    private static let iteratorResultPrefix = iteratorPrefix + "result:"
    private static let iteratorRequestPrefix = iteratorPrefix + "request:"

    static func isIteratorLocation(_ location: Location) -> Bool {
        isIteratorBindingName(location.name)
    }

    static func isIteratorProgress(_ location: Location) -> Bool {
        isIteratorLocation(location) && !isIteratorResult(location) && !location.name.hasPrefix(iteratorRequestPrefix)
    }

    static func isIteratorResult(_ location: Location) -> Bool {
        location.name.hasPrefix(iteratorResultPrefix)
    }

    static func isIteratorBindingName(_ name: String) -> Bool {
        name.hasPrefix(iteratorPrefix)
    }

    func iteratorLocation(_ reference: ScriptIteratorFact.Reference) -> Location {
        Location(
            name: Self.iteratorPrefix + reference.identity,
            scope: analysisScope
        )
    }

    func iteratorRequestLocation(_ request: ScriptInvocationEffects.IteratorRequest) -> Location {
        Location(
            name: "\(Self.iteratorRequestPrefix)\(request.iterator.identity):\(request.origin.rawValue):\(request.number)",
            scope: analysisScope
        )
    }

    /// Request outcomes are keyed by number, so each iterator numbers its requests once.
    func iteratorRequestCounterLocation(_ progress: Location) -> Location {
        Location(
            name: Self.iteratorRequestPrefix + progress.name.dropFirst(Self.iteratorPrefix.count) + ":next",
            scope: progress.scope
        )
    }

    func iteratorResultLocation(_ id: StableID) -> Location {
        Location(name: Self.iteratorResultPrefix + id.rawValue, scope: analysisScope)
    }
}

/// Historical queue positions share immutable blocks. Appending touches only the
/// new writes and the trailing blocks, and publication flattens the summary once.
struct ScriptIteratorDeferredWrites: Equatable, Sendable {
    private enum Contents: Sendable {
        case writes(Set<ScriptReceiverFlow.Mutation>)
        case pair(Block, Block)
    }

    private final class Block: Sendable {
        let rank: Int
        let contents: Contents

        init(_ contents: Contents, rank: Int) {
            self.rank = rank
            self.contents = contents
        }

        func collect(into result: inout Set<ScriptReceiverFlow.Mutation>) {
            switch contents {
            case let .writes(writes):
                result.formUnion(writes)
            case let .pair(first, second):
                first.collect(into: &result)
                second.collect(into: &result)
            }
        }
    }

    private var blocks: [Block] = []

    init(_ writes: Set<ScriptReceiverFlow.Mutation> = []) {
        append(writes)
    }

    mutating func append(_ writes: Set<ScriptReceiverFlow.Mutation>) {
        guard !writes.isEmpty else { return }
        var block = Block(.writes(writes), rank: 0)
        while let last = blocks.last, last.rank == block.rank {
            blocks.removeLast()
            block = Block(.pair(last, block), rank: block.rank + 1)
        }
        blocks.append(block)
    }

    var writes: Set<ScriptReceiverFlow.Mutation> {
        var result: Set<ScriptReceiverFlow.Mutation> = []
        for block in blocks {
            block.collect(into: &result)
        }
        return result
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        if lhs.blocks.count == rhs.blocks.count, zip(lhs.blocks, rhs.blocks).allSatisfy({ $0 === $1 }) {
            return true
        }
        return lhs.writes == rhs.writes
    }
}

extension ScriptInvocationEffects {
    /// The top-level statement containing a suspension, and the one to resume in. Only a top-level `yield`
    /// statement finishes when it resumes; any other suspension resumes inside its own statement.
    static func resumePosition(of site: Suspension, in body: SyntaxNode) -> (containing: Int, resume: Int) {
        let statements = body.children.filter(isOperand)
        guard let index = statements.firstIndex(where: { $0.range.utf16Range.contains(site.offset) }) else {
            return (0, 0)
        }
        let statement = statements[index]
        let expression = statement.kind == "expression_statement"
            ? statement.children.first(where: isOperand) : nil
        let finishes = site.isYield && expression?.kind == "yield_expression"
            && expression?.range.start.utf16Offset == site.offset && expression?.children
            .contains { $0.kind == "*" } == false
        return (index, finishes ? index + 1 : index)
    }

    static func isStandaloneAwait(_ site: Suspension, in statement: SyntaxNode) -> Bool {
        if statement.kind == "expression_statement", let expression = statement.children.first(where: isOperand) {
            return expression.kind == "await_expression" && expression.range.start.utf16Offset == site.offset
        }
        if ["lexical_declaration", "variable_declaration"].contains(statement.kind) {
            let declarations = statement.children.filter { $0.kind == "variable_declarator" }
            if declarations.count == 1, let initializer = declarations.first?.firstChild(fieldName: "value") {
                return initializer.kind == "await_expression" && initializer.range.start.utf16Offset == site.offset
            }
        }
        return false
    }
}

extension ScriptInvocationEffects {
    struct IteratorReplay {
        let body: SyntaxNode
        let location: Location
        let site: StableID
        let canReplayPrefix: Bool
        let isAsync: Bool

        var scope: Range<Int> {
            body.range.utf16Range
        }
    }
}
