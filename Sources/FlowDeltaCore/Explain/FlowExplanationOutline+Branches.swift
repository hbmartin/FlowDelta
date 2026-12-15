// MARK: Branches

package extension FlowExplanationOutline {
    /// The location's branch for a location, the function's, then the node's when the explanation has one.
    static func branches(for explanation: FlowExplanation) -> [Branch] {
        let side = explanation.side
        let location = locationBranch(explanation).map { [$0] } ?? []
        let node = explanation.node.map { [nodeBranch($0, side: side)] } ?? []
        return location + [functionBranch(explanation.function, side: side)] + node
    }
}

private extension FlowExplanationOutline {
    /// The line a location query named and the side it was read on, saying why when the base stood in for the target.
    static func locationBranch(_ explanation: FlowExplanation) -> Branch? {
        guard case let .location(path, line, asked) = explanation.query, let side = explanation.side else {
            return nil
        }
        var parts: [Part] = [.name("\(path):\(line)"), .text(" in the \(side.rawValue)")]
        if side == .base, asked == nil {
            parts.append(.text(", as no target function covers the line"))
        }
        return Branch(title: "Location", parts: parts)
    }

    static func functionBranch(_ function: FlowFunctionExplanation, side: FlowExplainSide?) -> Branch {
        let change = function.change
        var children = [Branch(title: "Change", parts: changeParts(change))]
        if !function.classifications.isEmpty {
            let names = function.classifications.map(\.rawValue).joined(separator: ", ")
            children.append(Branch(title: "Classifications", parts: [.text(names)]))
        }
        children.append(Branch(title: "Nodes", parts: [.text(counts(function.counts))]))
        if function.hiddenNodeCount > 0 {
            children.append(Branch(
                title: "Hidden as noise",
                parts: [.text(counted(function.hiddenNodeCount, "node"))]
            ))
        }
        let listed = function.triggers.count
        let total = function.triggerCount
        children.append(Branch(
            title: "Triggers",
            parts: total == 0 ? [.text("none")] : listed < total ? [.text("\(listed) of \(total)")] : [],
            children: function.triggers.map { trigger in
                let bases = joined(trigger.bases.map(\.rawValue))
                let effect = " affects \(counted(trigger.affectedCount, "node")) by \(bases)"
                return Branch(
                    parts: reference(
                        trigger.label,
                        id: trigger.nodeID,
                        state: trigger.state,
                        new: trigger.newLine,
                        old: trigger.oldLine
                    ) + [.text(effect)],
                    nodeID: trigger.label == nil ? nil : trigger.nodeID
                )
            }
        ))
        if let concern = function.concern {
            children.append(Branch(title: "Concern", parts: [.text("\(concern.title) (\(concern.kind.rawValue))")]))
        }
        return Branch(
            title: "Function",
            parts: [.name(function.name)] + declaration(of: function, side: side),
            children: children
        )
    }

    /// Where the function is declared: in the base when the explanation was read there or the target lacks it,
    /// otherwise in the target.
    static func declaration(of function: FlowFunctionExplanation, side: FlowExplainSide?) -> [Part] {
        let change = function.change
        let onBase = (side == .base || change.newLine == nil) && change.oldLine != nil
        let path = onBase ? change.oldPath ?? function.path : function.path
        guard !path.isEmpty else { return [] }
        let line = onBase ? change.oldLine : change.newLine
        return [.text(" at "), .name(line.map { "\(path):\($0 + 1)" } ?? path)]
            + (onBase ? [.text(" in the base")] : [])
    }

    /// The change's kind, where it came from when its name or path changed, and how it was matched.
    static func changeParts(_ change: FlowExplainEntityChange) -> [Part] {
        var parts: [Part] = [.text(change.kind.rawValue)]
        let renamed = change.oldName != nil && change.newName != nil && change.oldName != change.newName
        if renamed, let old = change.oldName {
            parts += [.text(" from "), .name(old)]
        }
        if let old = change.oldPath, let new = change.newPath, old != new {
            parts += [.text(renamed ? " in " : " from "), .name(old)]
        }
        if let confidence = change.confidence {
            parts.append(.text(", matched by \(confidence.tier.rawValue) \(score(confidence.score))"))
        }
        return parts
    }

    static func nodeBranch(_ node: FlowNodeExplanation, side: FlowExplainSide?) -> Branch {
        var state = node.state.rawValue
        if node.state != node.reportedState {
            state += ", reported \(node.reportedState.rawValue)"
        }
        var children: [Branch] = []
        if let old = node.oldLabel {
            let isBase = side == .base
            children.append(Branch(title: isBase ? "Now" : "Was", parts: [.code(isBase ? node.label : old)]))
        }
        if let confidence = node.confidence {
            let match = "\(confidence.tier.rawValue) \(score(confidence.score))"
            children.append(Branch(title: "Match", parts: [.text(match)]))
        }
        children.append(Branch(title: "Noise", parts: [.text(noise(of: node))]))
        children.append(causesBranch(node))
        children.append(Branch(
            title: "Affects",
            parts: [.text(node.affectedNodes.isEmpty ? "no nodes" : counted(node.affectedNodes.count, "node"))],
            children: node.affectedNodes.map(referenceBranch)
        ))
        children.append(sliceBranch("Forward slice", node.forwardSlice))
        children.append(sliceBranch("Backward slice", node.backwardSlice))
        if let coverage = node.coverage {
            children.append(Branch(title: "Coverage", parts: [.text(Self.coverage(coverage))]))
        }
        if let paths = node.paths {
            children.append(Branch(title: "Paths", parts: [.text(Self.paths(paths))]))
        }
        children.append(Branch(
            title: "Walkthrough",
            parts: node.steps.isEmpty ? [.text("no step")] : [],
            children: node.steps.map { step in
                Branch(
                    title: step.role == .highlighted ? "Highlighted by" : "Affected by",
                    parts: [.markdown(step.narration)]
                )
            }
        ))
        let label = side == .base ? node.oldLabel ?? node.label : node.label
        let startLine = side == .base && node.oldLine != nil
            ? Self.line(new: nil, old: node.oldLine)
            : Self.line(new: node.newLine, old: node.oldLine)
        let location = startLine.map { ", \($0)" } ?? ""
        return Branch(
            title: "Node",
            parts: [.code(label), .text(" (\(state)\(location))")],
            children: children
        )
    }

    /// The node's noise level, the policies that hide it, and the states other policies show it in.
    static func noise(of node: FlowNodeExplanation) -> String {
        var text = node.noise?.displayName ?? "none"
        let hiding = node.visibility.filter(\.hidden).map(\.policy.rawValue)
        if !hiding.isEmpty {
            text += "; hidden by " + joined(hiding)
        }
        let others = node.visibility.filter { !$0.hidden && $0.state != node.reportedState }
        var states: [DeltaState] = []
        for view in others where !states.contains(view.state) {
            states.append(view.state)
        }
        for state in states {
            let policies = others.filter { $0.state == state }.map(\.policy.rawValue)
            text += "; shown as \(state.rawValue) by " + joined(policies)
        }
        return text
    }

    static func causesBranch(_ node: FlowNodeExplanation) -> Branch {
        guard !node.causes.isEmpty else {
            return Branch(
                title: "Causes",
                parts: [.text(node.causesTruncated ? "not followed past the depth limit" : "none")]
            )
        }
        return Branch(
            title: "Causes",
            parts: node.causesTruncated ? [.text("some chains stop at the depth limit")] : [],
            children: node.causes.map(causeBranch)
        )
    }

    /// The links to the trigger, the trigger, and why its chain ends, with the trigger's own causes under it.
    static func causeBranch(_ cause: FlowExplainCause) -> Branch {
        var parts: [Part] = []
        for (index, link) in cause.links.enumerated() {
            parts += (index == 0 ? [] : [.text("; ")]) + [.text(link.basis.rawValue)]
            if let symbol = link.symbol {
                parts += [.text(" "), .code(symbol)]
            }
            if let mechanism = link.mechanism {
                parts.append(.text(" (\(mechanism.rawValue))"))
            }
        }
        parts.append(.text(" from "))
        parts += reference(cause.label, id: cause.nodeID, state: cause.state, new: cause.newLine, old: cause.oldLine)
        if let end = cause.end.flatMap(ending) {
            parts.append(.text(" — \(end)"))
        }
        return Branch(
            parts: parts,
            children: cause.causes.map(causeBranch),
            nodeID: cause.label == nil ? nil : cause.nodeID
        )
    }

    static func ending(_ end: FlowExplainChainEnd) -> String? {
        switch end {
        case .changed: nil
        case .unchanged: "the dependency itself changed"
        case .cycle: "cycle"
        case .repeated: "repeated"
        case .depthLimit: "depth limit"
        case .missing: "not in this function"
        }
    }

    static func sliceBranch(_ title: String, _ slice: FlowExplainSlice) -> Branch {
        let changes = slice.changedNodes.isEmpty ? "no changes" : counted(slice.changedNodes.count, "change")
        return Branch(
            title: title,
            parts: [.text("\(counted(slice.nodeCount, "node")), \(changes)")],
            children: slice.changedNodes.map(referenceBranch)
        )
    }

    static func referenceBranch(_ node: FlowExplainNodeReference) -> Branch {
        Branch(
            parts: reference(node.label, id: node.id, state: node.state, new: node.newLine, old: node.oldLine),
            nodeID: node.id
        )
    }

    /// A node's label as a code span with its state and line, such as `` `return 0` (added, line 3) ``, or its ID
    /// when the function has no such node.
    static func reference(_ label: String?, id: StableID, state: DeltaState?, new: Int?, old: Int?) -> [Part] {
        guard let label else { return [.text("node \(id.rawValue)")] }
        let details = [state?.rawValue, line(new: new, old: old)].compactMap(\.self)
        return [.code(label)] + (details.isEmpty ? [] : [.text(" (\(details.joined(separator: ", ")))")])
    }

    // MARK: Wording

    /// `line N` in the target, `base line N` in the base, 1-based.
    static func line(new: Int?, old: Int?) -> String? {
        if let new {
            return "line \(new + 1)"
        }
        return old.map { "base line \($0 + 1)" }
    }

    static func counts(_ counts: FlowExplainStateCounts) -> String {
        let states: [DeltaState] = [.added, .removed, .modified, .affected, .retained]
        let parts = states.compactMap { state in
            counts.count(of: state) == 0 ? nil : "\(counts.count(of: state)) \(state.rawValue)"
        }
        return parts.isEmpty ? "none" : parts.joined(separator: ", ")
    }

    /// The status, then any untested lines after a semicolon, then the reason the status is unknown as a sentence of
    /// its own.
    static func coverage(_ coverage: FlowExplainNodeCoverage) -> String {
        var text = coverage.status.displayName
        if let lines = coverage.untestedLines, !lines.isEmpty {
            let noun = lines.count == 1 ? "line" : "lines"
            text += "; untested \(noun) " + lines.map { "\($0 + 1)" }.joined(separator: ", ")
        }
        if let reason = coverage.reason {
            text += ". " + reason
        }
        return text
    }

    static func paths(_ paths: FlowExplainPaths) -> String {
        let count = paths.changes.count
        var text = if count == 0 {
            "no changed path passes the node"
        } else {
            (count == 1 ? "1 changed path passes" : "\(count) changed paths pass") + " the node: "
                + FlowPathChangeKind.allCases.compactMap { kind in
                    let matching = paths.changes.count { $0.kind == kind }
                    return matching == 0 ? nil : "\(matching) \(kind.rawValue)"
                }.joined(separator: ", ")
        }
        if paths.truncated {
            text += "; the path search was cut short, so some may be missing"
        }
        return text
    }

    /// A match score with two decimals, such as `0.95`.
    static func score(_ value: Double) -> String {
        let hundredths = Int((min(max(value, 0), 1) * 100).rounded())
        let fraction = hundredths % 100
        return "\(hundredths / 100).\(fraction < 10 ? "0" : "")\(fraction)"
    }

    static func counted(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }

    /// `a`, `a and b`, or `a, b and c`.
    static func joined(_ items: [String]) -> String {
        guard let last = items.last, items.count > 1 else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " and " + last
    }
}
