import FlowDeltaCore

/// How an export filters, groups, narrates and lays out a report. The default reproduces the 0.2 table, Mermaid and
/// Markdown output.
public struct FlowDeltaExportOptions: Hashable, Sendable {
    /// The noise the export shows as unchanged.
    public var noise: FlowNoisePolicy
    /// Orders the triage by concern group and notes a tangled revision.
    public var groupByConcern: Bool
    /// Appends the walkthrough steps to table, Markdown and JSON output.
    public var includeWalkthrough: Bool
    /// Lists unchanged entities in the table and Markdown triage. When false their rows are left out, along with a
    /// concern section that held only them; the summary line still counts every entity.
    public var listsUnchangedEntities: Bool
    /// The widest a table line may be, in terminal columns, or nil for no limit. The PATH column gives up width first,
    /// then ENTITY, each down to ``TextTable/truncationFloor`` columns. Only the table's lines are truncated. Zero
    /// and negative widths mean no limit and are stored as nil.
    public var maximumWidth: Int? {
        didSet {
            if maximumWidth.map({ $0 <= 0 }) == true {
                maximumWidth = nil
            }
        }
    }

    /// How table output marks each row's change kind. Other formats ignore it.
    public var style: TerminalStyle

    public init(noise: FlowNoisePolicy = .showAll, groupByConcern: Bool = false, includeWalkthrough: Bool = false) {
        self.init(
            noise: noise,
            groupByConcern: groupByConcern,
            includeWalkthrough: includeWalkthrough,
            listsUnchangedEntities: true
        )
    }

    public init(
        noise: FlowNoisePolicy = .showAll,
        groupByConcern: Bool = false,
        includeWalkthrough: Bool = false,
        listsUnchangedEntities: Bool = true,
        maximumWidth: Int? = nil,
        style: TerminalStyle = .plain
    ) {
        self.noise = noise
        self.groupByConcern = groupByConcern
        self.includeWalkthrough = includeWalkthrough
        self.listsUnchangedEntities = listsUnchangedEntities
        self.maximumWidth = maximumWidth.flatMap { $0 > 0 ? $0 : nil }
        self.style = style
    }

    public static let `default` = FlowDeltaExportOptions()
}

/// What an export renders once its options are applied.
struct ExportContext {
    let report: RevisionFlowDeltaReport
    let options: FlowDeltaExportOptions
    /// The triage sections the table and Markdown list.
    let sections: [ExportTriageSection]
    /// Function deltas in triage order.
    let functions: [FunctionFlowDelta]
    /// Lines after the summary: hidden noise and a tangled revision.
    let notes: [String]
    let walkthrough: [FlowWalkthroughStep]?

    init(report original: RevisionFlowDeltaReport, options: FlowDeltaExportOptions) {
        report = FlowNoiseFilter.apply(options.noise, to: original)
        self.options = options
        let triage = FlowTriage.sections(for: report, groupsByConcern: options.groupByConcern)
        sections = Self.listed(triage, includingUnchanged: options.listsUnchangedEntities)
        var notes: [String] = []
        let hidden = FlowNoiseFilter.hiddenNodeCount(options.noise, in: original)
        if hidden > 0 {
            notes.append("Noise: \(hidden) node change\(hidden == 1 ? "" : "s") hidden (\(options.noise.rawValue)).")
        }
        if options.groupByConcern, report.isTangled {
            let count = (report.concerns ?? []).count { $0.kind == .behavioral }
            notes.append("Tangled revision: \(count) separate behavioral concerns.")
        }
        self.notes = notes
        let triageFunctions = triage.flatMap(\.entries).compactMap(\.function)
        functions = options.groupByConcern ? triageFunctions : report.functionDeltas
        if options.includeWalkthrough {
            let ordered = FlowTriage.sections(for: original, groupsByConcern: options.groupByConcern)
                .flatMap(\.entries).compactMap(\.function)
            walkthrough = FlowWalkthrough.steps(for: ordered, policy: options.noise)
        } else {
            walkthrough = nil
        }
    }

    /// The sections as listed: without unchanged entries unless `includingUnchanged`. A section the filter empties
    /// is dropped, except the ungrouped list, which keeps its header as it does for a report without entities.
    private static func listed(
        _ sections: [FlowTriageSection],
        includingUnchanged: Bool
    ) -> [ExportTriageSection] {
        sections.compactMap { section in
            let entries = includingUnchanged ? section.entries : section.entries.filter { $0.change.kind != .unchanged }
            guard !entries.isEmpty || section.entries.isEmpty || section.title == nil else { return nil }
            return ExportTriageSection(heading: section.heading, entries: entries)
        }
    }
}

/// A run of triage entries as an export lists them.
struct ExportTriageSection {
    /// The heading an export writes above the section, or nil for an ungrouped list.
    let heading: String?
    let entries: [FlowTriageEntry]
}

extension FlowTriageSection {
    /// The heading an export writes above the section, or nil for an ungrouped list.
    var heading: String? {
        guard let title else { return nil }
        return kind.map { "\(title) — \($0.rawValue)" } ?? title
    }
}
