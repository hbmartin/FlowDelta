extension ScriptInvocationEffects {
    /// Finish the current request, then deliver one segment to each queued request in order.
    mutating func drain(
        _ pending: ScriptIteratorFact.Pending,
        advances: Int,
        replay: IteratorReplay,
        sequence: [IteratorStatement]?,
        from state: State,
        context: Context,
        recording iterator: ScriptIteratorFact.Reference
    ) -> [Path] {
        var settling = state
        // While this request settles, common await handling must not apply its speculative summary.
        let waiting = ScriptCallbackValue(truth: .truthy, iterator: .progress(.ready(pending.frame)))
        settling.values[replay.location] = waiting
        var paths: [Path] = if pending.site != nil, pending.frame.suspension != nil {
            resumeProtectedRequest(pending.frame, replay: replay, from: settling, context: context)
        } else if let site = pending.site, let sequence {
            settleActive(site, pending: pending, replay: replay, sequence: sequence, from: settling, context: context)
        } else {
            completeAdvance(replay, sequence: sequence, frame: pending.frame, from: settling, context: context)
        }
        guard !exhausted else {
            return unresolvedDrain(paths, pending: pending, replay: replay, fallback: settling)
        }
        paths = settleAdvance(
            paths, number: pending.firstRequest, pending: pending, replay: replay, recording: iterator
        )
        var unresolved: [Path] = []
        for index in 0 ..< advances {
            let number = pending.firstRequest + index + 1
            var resolved: [Path] = []
            for path in mergedAdvances(paths, at: replay.location) {
                let outcomes = drainStep(path, replay: replay, sequence: sequence, context: context)
                if exhausted {
                    unresolved += unresolvedDrain(outcomes, pending: pending, replay: replay, fallback: path.state)
                } else {
                    resolved += settleAdvance(
                        outcomes, number: number, pending: pending, replay: replay, recording: iterator
                    )
                }
            }
            paths = resolved
            if paths.isEmpty {
                break
            }
        }
        return paths + unresolved
    }

    private mutating func drainStep(
        _ path: Path, replay: IteratorReplay, sequence: [IteratorStatement]?, context: Context
    ) -> [Path] {
        guard path.exit != .blocked, consumeVisit() else { return [path] }
        let progress = iteratorProgress(at: replay.location, state: path.state)
        switch progress {
        case let .ready(frame):
            return completeAdvance(replay, sequence: sequence, frame: frame, from: path.state, context: context)
        case .complete:
            // A rejection belongs to its own request. Later advances of a closed iterator are done.
            return [Path(exit: .normal, state: path.state)]
        default:
            return uncertainAdvance(replay, progress: progress, from: path.state, context: context, canEnter: false)
        }
    }

    private mutating func unresolvedDrain(
        _ paths: [Path], pending: ScriptIteratorFact.Pending, replay: IteratorReplay, fallback: State
    ) -> [Path] {
        let sources = paths.isEmpty ? [Path(exit: .normal, state: fallback)] : paths
        return sources.flatMap { path in
            if path.exit == .blocked {
                return [path]
            }
            var widened = path.state
            for write in pending.deferred {
                applyWrite(write, definite: false, to: &widened)
            }
            let frame = iteratorProgress(at: replay.location, state: widened).frame ?? pending.frame
            publish(.uncertain(frame, pending.deferred), replay: replay, state: &widened)
            return settle(.unknown, from: widened)
        }
    }

    private mutating func settleAdvance(
        _ paths: [Path],
        number: Int,
        pending: ScriptIteratorFact.Pending,
        replay: IteratorReplay,
        recording iterator: ScriptIteratorFact.Reference
    ) -> [Path] {
        invocationPaths(paths, isAsync: true, awaits: true, returnsResult: false).map { outcome in
            var path = outcome
            guard let origin = pending.origin, number <= pending.firstRequest + pending.queued,
                  path.exit == .normal || path.exit == .thrown || path.exit == .blocked
            else { return path }
            // Keep observed settlements independent of progress, which may widen at a caller join.
            rememberIteratorOutcome(&path, iterator: iterator, origin: origin, number: number, at: replay.site)
            guard case .complete(nil) = iteratorProgress(at: replay.location, state: path.state) else { return path }
            let completion = ScriptIteratorFact.Completion(
                origin: origin,
                terminalRequest: number,
                lastAdmitted: pending.firstRequest + pending.queued,
                exit: path.exit
            )
            recordIterator(
                .progress(.complete(completion)),
                at: replay.location,
                site: replay.site,
                state: &path.state
            )
            return path
        }
    }

    private mutating func settleActive(
        _ site: Suspension,
        pending: ScriptIteratorFact.Pending,
        replay: IteratorReplay,
        sequence: [IteratorStatement],
        from settling: State,
        context: Context
    ) -> [Path] {
        let adoption = site.adoption ?? [site.mayReject ? .unknown : .fulfilled]
        var paths: [Path] = []
        for settlement in adoption {
            for var settled in settle(settlement, from: settling) {
                if settled.exit == .thrown || settled.exit == .blocked {
                    recordIterator(
                        .progress(.complete()),
                        at: replay.location,
                        site: replay.site,
                        state: &settled.state
                    )
                    paths.append(settled)
                } else if site.isYield {
                    paths.append(settled)
                } else {
                    var resumed = context
                    resumed.resumingAt = site.offset
                    paths += runSegment(
                        replay, sequence: sequence, frame: pending.frame, from: settled.state, context: resumed
                    )
                }
            }
        }
        return paths
    }

    private enum IteratorPosition: Hashable {
        case ready(Int, Suspension?)
        case pending(StableID?, Int, Int, Int, Suspension?, Suspension?, canStart: Bool, hasOverflow: Bool)
        case complete(ScriptIteratorFact.Completion?)
        case uncertain(Int?)
        case orderedQueue(ScriptIteratorFact.Pending)

        init(_ progress: ScriptIteratorFact.Progress) {
            switch progress {
            case let .ready(frame): self = .ready(frame.statement, frame.suspension)
            case let .pending(pending) where !pending.tail.isEmpty:
                self = .orderedQueue(pending)
            case let .pending(pending):
                self = .pending(
                    pending.origin,
                    pending.firstRequest,
                    pending.queued,
                    pending.frame.statement,
                    pending.frame.suspension,
                    pending.site,
                    canStart: pending.canStart,
                    hasOverflow: pending.hasOverflow
                )
            case let .complete(completion): self = .complete(completion)
            case let .uncertain(frame, _, _): self = .uncertain(frame?.statement)
            }
        }
    }

    private struct AdvancePath: Hashable {
        let exit: Exit
        let position: IteratorPosition
    }

    func mergedAdvances(_ paths: [Path], at location: Location) -> [Path] {
        var order: [AdvancePath] = []
        var groups: [AdvancePath: [State]] = [:]
        for path in paths {
            let key = AdvancePath(
                exit: path.exit,
                position: IteratorPosition(iteratorProgress(at: location, state: path.state))
            )
            if groups[key] == nil {
                order.append(key)
            }
            groups[key, default: []].append(path.state)
        }
        return order.map { Path(exit: $0.exit, state: joined(groups[$0] ?? [])) }
    }
}
