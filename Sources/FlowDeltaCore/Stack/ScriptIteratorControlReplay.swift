extension ScriptInvocationEffects {
    struct IteratorResume {
        let site: Suspension
        let injected: Exit
    }

    mutating func injectIteratorResume(at node: SyntaxNode, state: State, context: Context) -> Bool? {
        guard let resume = context.iteratorResume, resume.site.offset == node.range.start.utf16Offset else {
            return nil
        }
        if resume.injected == .normal {
            return true
        }
        stop(Path(exit: resume.injected, state: state))
        return false
    }

    mutating func resumeIteratorFinalizer(_ finalizer: SyntaxNode, state: inout State, context: Context) -> Bool? {
        guard let offset = context.iteratorResume?.site.offset, finalizer.range.utf16Range.contains(offset) else {
            return nil
        }
        let exit = context.iteratorUnwind[finalizer.id] ?? .normal
        guard visit(finalizer, state: &state, context: context) else { return false }
        return resume([Path(exit: exit, state: state)], state: &state)
    }

    mutating func visitAsyncIteratorReturn(
        _ node: SyntaxNode, operand: SyntaxNode, state: inout State, context: Context
    ) -> Bool {
        if let cursor = context.iteratorResume, cursor.site.iteratorKind == .returnValue,
           cursor.site.offset == node.range.start.utf16Offset
        {
            stop(Path(exit: cursor.injected == .normal ? .returned(.unknown) : cursor.injected, state: state))
            return false
        }
        var capturing = context
        let sites = Set(ScriptReceiverFlow.resultNodes(in: operand).map(\.id))
        capturing.capturing.formUnion(sites)
        capturing.awaiting.subtract(sites)
        capturing.returning.subtract(sites)
        guard visit(operand, state: &state, context: capturing) else { return false }
        let settlements = awaitSettlements(of: operand, in: &state)
        if context.mode == .completion {
            for settlement in settlements {
                for var path in settle(settlement, from: state) {
                    if path.exit != .blocked {
                        applyDetachedWrites(to: &path.state, excludingIterator: context.replayingIterator)
                    }
                    stop(Path(exit: path.exit == .normal ? .returned(.unknown) : path.exit, state: path.state))
                }
            }
        } else {
            let site = Suspension(
                offset: node.range.start.utf16Offset,
                mayReject: settlements.contains { $0 != .fulfilled && $0 != .never },
                adoption: settlements,
                iteratorUnwind: context.iteratorUnwind,
                iteratorKind: .returnValue
            )
            stop(Path(exit: .suspended(site), state: state))
        }
        return false
    }

    func supportsProtectedResume(_ replay: IteratorReplay) -> Bool {
        flow.iteratorSchedules[replay.body.id]?.supportsProtectedResume == true
    }

    /// A saved site that the structured replay cannot resume leaves the generator at an unknown position, as an
    /// exhausted replay does. Callers check this before `runProtectedIterator`, so no caller can then record the
    /// fallback as a completed generator.
    mutating func widenUnresumableIterator(
        _ replay: IteratorReplay, frame: ScriptIteratorFact.Frame, from state: State
    ) -> [Path]? {
        guard let site = frame.suspension, !ScriptIteratorSchedule.canResumeProtectedSite(site, in: replay.body)
        else { return nil }
        var widened = restoringIterator(frame, to: state)
        widen([replay.body], state: &widened)
        publish(.uncertain(frame, []), replay: replay, state: &widened)
        return [Path(exit: .normal, state: widened), Path(exit: .thrown, state: widened)]
    }

    /// Callers resuming an `await`, a return value or a loop step first rule out an unresumable site with
    /// `widenUnresumableIterator`. A saved `yield` is always resumable: ordered and protected bodies keep every
    /// `yield` directly in a resumable statement.
    mutating func runProtectedIterator(
        _ replay: IteratorReplay,
        frame: ScriptIteratorFact.Frame,
        injected: Exit = .normal,
        from state: State,
        context: Context
    ) -> [Path] {
        var nested = Context(active: context.active, mode: replay.isAsync ? .deferredPrefix : .completion)
        nested.isAsync = replay.isAsync
        nested.iteratorReplay = true
        nested.structuredIterator = true
        nested.replayingIterator = replay.location
        nested.deferredScope = context.deferredScope
        nested.callSites = context.callSites
        if let site = frame.suspension {
            nested.iteratorResume = IteratorResume(site: site, injected: injected)
            nested.iteratorUnwind = site.iteratorUnwind
        }
        let checkpoint = stopCheckpoint()
        let callerControls = controls
        controls = []
        var local = restoringIterator(frame, to: state)
        let continues = visit(replay.body, state: &local, context: nested)
        var paths = takeStops(from: checkpoint)
        controls = callerControls
        if continues {
            paths.append(Path(exit: .normal, state: local))
        }
        if exhausted {
            widen([replay.body], state: &local)
            publish(.uncertain(frame, []), replay: replay, state: &local)
            return [Path(exit: .normal, state: local), Path(exit: .thrown, state: local)]
        }
        return paths
    }

    func protectedFrame(
        at site: Suspension, replay: IteratorReplay, from state: State
    ) -> ScriptIteratorFact.Frame {
        .init(
            statement: Self.resumePosition(of: site, in: replay.body).resume,
            scope: replay.scope,
            state: state,
            suspension: site
        )
    }

    mutating func publishProtectedPrefix(_ path: Path, replay: IteratorReplay) -> Path {
        var output = path
        if case let .suspended(site) = path.exit {
            let frame = protectedFrame(at: site, replay: replay, from: path.state)
            var pending = openQueue(
                .init(frame: frame, site: site, yieldedAt: site.isYield ? site.offset : nil),
                replay: replay,
                state: path.state
            )
            if !site.blocked, site.adoption != [.never] {
                lookAhead(&pending, sequence: nil, replay: replay, from: path.state, adoption: site.adoption)
            }
            publish(.pending(pending), replay: replay, state: &output.state)
        } else if !exhausted {
            publish(.complete(), replay: replay, state: &output.state)
        }
        return output
    }

    /// The operand at the recorded site and every preceding statement already ran during the prefix.
    static func protectedSuffix(of body: SyntaxNode, after site: Suspension) -> [SyntaxNode] {
        var pending = [body]
        var roots: [SyntaxNode] = []
        while let node = pending.popLast() {
            guard node.range.end.utf16Offset > site.offset else { continue }
            if node.range.start.utf16Offset > site.offset {
                roots.append(node)
            } else if node.kind == "if_statement" {
                if let taken = node.children.first(where: { $0.range.utf16Range.contains(site.offset) }) {
                    pending.append(taken)
                }
            } else if node.kind != "yield_expression", node.kind != "await_expression" {
                pending += node.children.reversed().filter(isOperand)
            }
        }
        return roots
    }

    /// Effects on entry to the saved site's handlers, with no traversal of the suspended operand or its prefix.
    static func protectedAbruptSuffix(of body: SyntaxNode, at site: Suspension, throwing: Bool) -> [SyntaxNode] {
        var ancestors: [(SyntaxNode, SyntaxNode)] = []
        var node = body
        while let child = node.children.first(where: { isOperand($0) && $0.range.utf16Range.contains(site.offset) }) {
            ancestors.append((node, child))
            node = child
        }
        var roots: [SyntaxNode] = []
        var handled = false
        for (owner, suspendedIn) in ancestors.reversed() {
            if owner.kind == "try_statement" {
                if throwing, owner.firstChild(fieldName: "body")?.id == suspendedIn.id,
                   let handler = owner.firstChild(fieldName: "handler")
                {
                    roots.append(handler)
                    handled = true
                }
                if let finalizer = owner.firstChild(fieldName: "finalizer"), finalizer.id != suspendedIn.id {
                    roots.append(finalizer)
                }
            } else if handled, owner.kind == "statement_block" {
                roots += owner.children.filter {
                    isOperand($0) && $0.range.start.utf16Offset >= suspendedIn.range.end.utf16Offset
                }
            }
        }
        return roots
    }

    mutating func finishProtectedIterator(
        _ paths: [Path], replay: IteratorReplay, context: Context
    ) -> [Path] {
        var work = Array(paths.reversed())
        var outcomes: [Path] = []
        while let path = work.popLast() {
            guard case let .suspended(site) = path.exit else {
                var completed = path
                if !exhausted {
                    publish(.complete(), replay: replay, state: &completed.state)
                }
                outcomes += invocationPaths(
                    [completed], isAsync: replay.isAsync, awaits: replay.isAsync, returnsResult: false
                )
                continue
            }
            let frame = protectedFrame(at: site, replay: replay, from: path.state)
            if site.blocked {
                outcomes.append(blockedProtectedIterator(at: frame, replay: replay, state: path.state))
                continue
            }
            let settled = replay.isAsync
                ? (site.adoption ?? [site.mayReject ? .unknown : .fulfilled]).flatMap { settle($0, from: path.state) }
                : [Path(exit: .normal, state: path.state)]
            for var result in settled {
                if replay.isAsync, result.exit != .blocked {
                    applyDetachedWrites(to: &result.state, excludingIterator: replay.location)
                }
                let resumedFrame = protectedFrame(at: site, replay: replay, from: result.state)
                if result.exit == .blocked {
                    outcomes.append(blockedProtectedIterator(at: frame, replay: replay, state: result.state))
                } else if site.isYield, result.exit == .normal {
                    publish(.ready(resumedFrame), replay: replay, state: &result.state)
                    outcomes.append(result)
                } else if let unknown = widenUnresumableIterator(replay, frame: resumedFrame, from: result.state) {
                    outcomes += unknown
                } else if !consumeVisit() {
                    widen([replay.body], state: &result.state)
                    publish(.uncertain(resumedFrame, []), replay: replay, state: &result.state)
                    outcomes += [Path(exit: .normal, state: result.state), Path(exit: .thrown, state: result.state)]
                } else {
                    work += runProtectedIterator(
                        replay, frame: resumedFrame, injected: result.exit, from: result.state, context: context
                    ).reversed()
                }
            }
        }
        return outcomes
    }

    mutating func resumeProtectedRequest(
        _ frame: ScriptIteratorFact.Frame, replay: IteratorReplay, from state: State, context: Context
    ) -> [Path] {
        guard let site = frame.suspension else { return [] }
        return finishProtectedIterator(
            [Path(exit: .suspended(site), state: restoringIterator(frame, to: state))],
            replay: replay,
            context: context
        )
    }

    private mutating func blockedProtectedIterator(
        at frame: ScriptIteratorFact.Frame, replay: IteratorReplay, state: State
    ) -> Path {
        var blocked = state
        publish(.ready(frame), replay: replay, state: &blocked)
        return Path(exit: .blocked, state: blocked)
    }
}
