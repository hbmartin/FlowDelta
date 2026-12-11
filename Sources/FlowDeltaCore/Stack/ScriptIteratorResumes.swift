extension ScriptInvocationEffects {
    /// A settled request can let the next advance start at its saved continuation.
    mutating func widenSettledResumes(
        _ pending: ScriptIteratorFact.Pending, replay: IteratorReplay, state: inout State
    ) {
        guard pending.mayHaveSettled else { return }
        let statements = replay.body.children.filter(Self.isOperand)
        let start = pending.frame.statement
        guard start < statements.count else { return }
        let initial = pending.yieldedAt.map { $0 < statements[start].range.start.utf16Offset } == true
        let prefix = ScriptIteratorPrefix(
            flow: flow,
            statements: statements[start...],
            isAsync: replay.isAsync,
            resumeAfter: pending.yieldedAt ?? statements[start].range.start.utf16Offset,
            includeInitialPrefix: initial
        )
        guard !prefix.immediate.isEmpty else { return }
        var widened = restoringIterator(pending.frame, to: state)
        widen(
            prefix.immediate,
            state: &widened,
            operationsOnly: true,
            synchronousOnly: true,
            delegating: prefix.delegatedSites
        )
        state = removingScope(replay.scope, from: joined([state, widened]))
    }

    /// Join the prefix effects of all reachable later yield positions in one traversal.
    mutating func otherResumes(
        _ replay: IteratorReplay, progress: ScriptIteratorFact.Progress, covering covered: Int, from state: State
    ) -> Path? {
        guard case .uncertain = progress else { return nil }
        let start = progress.frame?.statement ?? 0
        let statements = replay.body.children.filter(Self.isOperand)
        guard start < statements.count else { return nil }
        let prefix = ScriptIteratorPrefix(
            flow: flow,
            statements: statements[start...],
            isAsync: replay.isAsync,
            resumeAfter: statements[start].range.start.utf16Offset,
            includeInitialPrefix: start != covered
        )
        guard start != covered || !prefix.resumePoints.isEmpty else { return nil }
        flow.iteratorPreviews.recordResumePoints(prefix.resumePoints.count, transfers: prefix.visitedTransfers)
        var widened = restoringIterator(progress.frame, to: state)
        let adopted = widen(
            prefix.immediate,
            state: &widened,
            operationsOnly: true,
            synchronousOnly: true,
            adopting: prefix.adoptedSites,
            delegating: prefix.delegatedSites
        ).adopted
        var deferred = progress.deferred
        if replay.isAsync {
            var later = State(values: widened.values)
            widen(prefix.deferred, state: &later, operationsOnly: true, delegating: prefix.delegatedSites)
            deferred = deferred.union(later.writes).union(adopted).filter {
                !replay.scope.contains($0.location.scope.lowerBound)
                    && !ScriptReceiverFlow.isIteratorLocation($0.location)
            }
        }
        publish(.uncertain(progress.frame, deferred), replay: replay, state: &widened)
        return Path(exit: .normal, state: widened)
    }

    func canThrowOnAdvance(_ replay: IteratorReplay, progress: ScriptIteratorFact.Progress) -> Bool {
        let statements = replay.body.children.filter(Self.isOperand).dropFirst(progress.frame?.statement ?? 0)
        let resumeAfter: Int? = if case .uncertain = progress {
            statements.first?.range.start.utf16Offset
        } else {
            nil
        }
        return ScriptIteratorPrefix(
            flow: flow, statements: statements, isAsync: replay.isAsync, resumeAfter: resumeAfter
        ).canThrowBeforeSuspending
    }

    func restoringIterator(_ frame: ScriptIteratorFact.Frame?, to state: State) -> State {
        guard let frame else { return state }
        var result = state
        result.values.merge(frame.values) { _, local in local }
        result.receiverHints.merge(frame.hints) { _, local in local }
        result.initialized.formUnion(frame.initialized)
        result.maybeInitialized.formUnion(frame.maybeInitialized)
        return result
    }
}
