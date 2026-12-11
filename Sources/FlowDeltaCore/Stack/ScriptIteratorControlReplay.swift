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

    func supportsProtectedResume(_ replay: IteratorReplay) -> Bool {
        flow.iteratorSchedules[replay.body.id]?.supportsProtectedResume == true
    }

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
            var pending = ScriptIteratorFact.Pending(
                frame: frame, site: site, origin: replay.site, yieldedAt: site.isYield ? site.offset : nil
            )
            if !site.blocked {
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
                outcomes += invocationPaths([completed], isAsync: replay.isAsync, awaits: true, returnsResult: false)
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
                let resumedFrame = protectedFrame(at: site, replay: replay, from: result.state)
                if result.exit == .blocked {
                    outcomes.append(blockedProtectedIterator(at: frame, replay: replay, state: result.state))
                } else if site.isYield, result.exit == .normal {
                    publish(.ready(resumedFrame), replay: replay, state: &result.state)
                    outcomes.append(result)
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
