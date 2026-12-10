extension ScriptInvocationEffects {
    /// A request that may have settled stopped at a later yield, so this advance may start there.
    mutating func widenSettledResumes(
        _ pending: ScriptIteratorFact.Pending, replay: IteratorReplay, state: inout State
    ) {
        guard pending.mayHaveSettled else { return }
        let statements = replay.body.children.filter(Self.isOperand)
        var widened = restoringIterator(pending.frame, to: state)
        for start in Self.settledResumePoints(in: replay.body, from: pending.frame.statement)
            where start < statements.count
        {
            let prefix = ScriptIteratorPrefix(flow: flow, statements: statements[start...])
            widen(
                prefix.immediate,
                state: &widened,
                operationsOnly: true,
                synchronousOnly: true,
                delegating: prefix.delegatedSites
            )
        }
        state = removingScope(replay.scope, from: widened)
    }

    /// An uncertain position may be ready just past any later yield, not only at its saved statement.
    /// Starting at one of those points runs its synchronous prefix now and delays the rest. The
    /// returned path covers every such point except `covered`, which the caller replays itself.
    mutating func otherResumes(
        _ replay: IteratorReplay, progress: ScriptIteratorFact.Progress, covering covered: Int, from state: State
    ) -> Path? {
        guard case .uncertain = progress else { return nil }
        let start = progress.frame?.statement ?? 0
        let statements = replay.body.children.filter(Self.isOperand)
        let points = Set([start] + Self.settledResumePoints(in: replay.body, from: start))
            .filter { $0 != covered && $0 < statements.count }
        guard !points.isEmpty else { return nil }
        flow.iteratorPreviews.recordResumePoints(points.count)
        // One widening covers every point, so the cost grows with the operations, not the points.
        var immediate: [SyntaxNode] = []
        var delayed: [SyntaxNode] = []
        var adopting: Set<StableID> = []
        var delegating: Set<StableID> = []
        for point in points.sorted() {
            let prefix = ScriptIteratorPrefix(flow: flow, statements: statements[point...])
            immediate += prefix.immediate
            delayed += prefix.deferred
            adopting.formUnion(prefix.adoptedSites)
            delegating.formUnion(prefix.delegatedSites)
        }
        var widened = restoringIterator(progress.frame, to: state)
        let adopted = widen(
            immediate,
            state: &widened,
            operationsOnly: true,
            synchronousOnly: true,
            adopting: adopting,
            delegating: delegating
        ).adopted
        var later = State(values: widened.values)
        widen(delayed, state: &later, operationsOnly: true, delegating: delegating)
        let deferred = progress.deferred.union(later.writes).union(adopted).filter {
            !replay.scope.contains($0.location.scope.lowerBound) && !ScriptReceiverFlow.isIteratorLocation($0.location)
        }
        publish(.uncertain(progress.frame, deferred), replay: replay, state: &widened)
        return Path(exit: .normal, state: widened)
    }
}
