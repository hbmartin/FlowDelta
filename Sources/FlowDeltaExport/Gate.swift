import FlowDeltaCore

/// Decides whether a report fails a check, such as a CI step that rejects a revision with behavioral changes.
public struct FlowDeltaGate: Hashable, Sendable {
    /// What trips a gate. The raw values are the spellings a command line accepts.
    public enum Condition: String, CaseIterable, Codable, Sendable {
        /// An `added` entity change, as the summary line counts it. Added nodes inside a changed entity do not count.
        case added
        /// A `removed` entity change, as the summary line counts it.
        case removed
        /// A `modified` entity change that the noise policy does not hide entirely: one without a function delta,
        /// or one whose function delta is not all noise the policy hides (`FlowNoiseFilter.noiseLevel(of:)`). A
        /// changed signature over an unchanged body counts. Moves and renames do not.
        case modified
        /// A node still `affected` once the noise policy is applied, so an affected node whose triggers are all
        /// hidden noise does not count.
        case affected
        /// A change that can change behavior. In a report with concerns, a `behavioral` concern. In a report without
        /// them, any of:
        /// - an added or removed entity;
        /// - a modified entity without a function delta, such as a type, stored property or constant;
        /// - a modified, moved or renamed entity whose declaration header differs between base and target
        ///   (`SourceEntity.hasSameDeclarationHeader(as:)`), such as a new parameter default or modifier;
        /// - a modified, moved or renamed entity whose function delta adds, removes or modifies a node and is not
        ///   all noise (`FlowNoiseFilter.noiseLevel(of:)` is nil).
        ///
        /// The noise policy does not apply, because it hides only changes that are not behavioral.
        case behavioral
        /// Two or more behavioral concerns (`RevisionFlowDeltaReport.isTangled`). A report without concerns is
        /// never tangled.
        case tangled
        /// Any of the other conditions, whether or not the gate lists them.
        case any
    }

    public let conditions: Set<Condition>

    public init(conditions: Set<Condition>) {
        self.conditions = conditions
    }

    /// The gate's conditions that `report` trips when its noise is shown as `noise` shows it, in `Condition.allCases`
    /// order. Empty when the report passes.
    public func evaluate(_ report: RevisionFlowDeltaReport, noise: FlowNoisePolicy) -> [Condition] {
        guard !conditions.isEmpty else { return [] }
        var tripped: Set<Condition> = []
        for file in report.files {
            let functions = Dictionary(grouping: file.functionDeltas) { $0.entityChange.entityID }
            for change in file.entityChanges {
                let function = functions[change.entityID]?.first { $0.entityChange == change }
                tripped.formUnion(Self.conditions(of: change, function: function, noise: noise))
            }
        }
        let shown = report.functionDeltas.lazy.map { FlowNoiseFilter.apply(noise, to: $0).function }
        if shown.contains(where: { $0.nodes.contains { $0.state == .affected } }) {
            tripped.insert(.affected)
        }
        if let concerns = report.concerns {
            tripped.remove(.behavioral)
            if concerns.contains(where: { $0.kind == .behavioral }) {
                tripped.insert(.behavioral)
            }
        }
        if report.isTangled {
            tripped.insert(.tangled)
        }
        if !tripped.isEmpty {
            tripped.insert(.any)
        }
        return Condition.allCases.filter { conditions.contains($0) && tripped.contains($0) }
    }

    /// The entity-level conditions `change` trips, with `behavioral` as a report without concerns decides it.
    private static func conditions(
        of change: EntityChange,
        function: FunctionFlowDelta?,
        noise: FlowNoisePolicy
    ) -> Set<Condition> {
        switch change.kind {
        case .added:
            return [.added, .behavioral]
        case .removed:
            return [.removed, .behavioral]
        case .unchanged:
            return []
        case .modified, .moved, .renamed:
            var tripped: Set<Condition> = []
            // Nil without a function delta or with a real change, and no policy hides nil.
            let level = function.flatMap(FlowNoiseFilter.noiseLevel(of:))
            if change.kind == .modified, !noise.hides(level) {
                tripped.insert(.modified)
            }
            let changesNodes = function?.nodes.contains { [.added, .removed, .modified].contains($0.state) } == true
            let changesEdges = function?.edges.contains { $0.state != .retained } == true
                || function?.dataFlow?.edges.contains { $0.state != .retained } == true
            let changesHeader = change.old.flatMap { old in
                change.new.map { !old.hasSameDeclarationHeader(as: $0) }
            } ?? false
            if (change.kind == .modified && function == nil) || changesHeader
                || ((changesNodes || changesEdges) && level == nil)
            {
                tripped.insert(.behavioral)
            }
            return tripped
        }
    }
}
