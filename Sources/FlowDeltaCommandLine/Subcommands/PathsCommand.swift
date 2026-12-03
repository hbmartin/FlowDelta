@preconcurrency import ArgumentParser
import FlowDeltaCore
import FlowDeltaExport

/// `flowdelta paths`: lists the execution paths that two revisions add, remove, retarget or modify in each changed
/// function.
struct PathsCommand: ContextualCommand {
    static let configuration = CommandConfiguration(
        commandName: "paths",
        abstract: "List the execution paths a change adds, removes or changes in each function.",
        discussion: """
        Paths come from the code's syntax alone, so some may be infeasible at run time. Exit status: 0 on \
        success, 1 on an error or a --function that names no function or several, and 64 on a usage error.
        """
    )

    @OptionGroup var source: FeatureReportOptions

    @OptionGroup var output: FeatureOutputOptions

    @OptionGroup var noise: FeatureNoiseOptions

    @Option(
        name: .long,
        help: ArgumentHelp(
            "Only this function: its qualified name, the name without parameters, or its last part.",
            valueName: "name"
        )
    )
    var function: String?

    @Option(
        name: .long,
        help: ArgumentHelp("List at most this many path changes per function (default: 64).", valueName: "count")
    )
    var limit: Int?

    func validate() throws {
        if let limit, limit < 1 {
            throw ValidationError("--limit must be at least 1.")
        }
        if function?.isEmpty == true {
            throw ValidationError("--function needs a name.")
        }
    }

    func run(context: CommandContext) throws {
        let writer = try output.writer(context: context)
        let report = try source.load(context: context, writesToFile: output.output != nil)
        let only = try report.lookUp(context: context) {
            try function.map { try FeatureLookup.functionID(named: $0, in: report, noise: noise.noise) }
        }
        let delta = Self.paths(of: report, noise: noise.noise, only: only, limit: limit)
        let text = switch output.resolvedFormat {
        case .text: PathDeltaRenderer().text(delta)
        case .markdown: PathDeltaRenderer().markdown(delta)
        case .json: try PathDeltaRenderer().json(delta)
        }
        let closed = try writer.write(text)
        try report.exitIfAnalysisFailed(context: context)
        if closed {
            throw OutputWriterError.brokenPipe
        }
    }

    /// The path delta of `report` as `noise` shows it, for every function delta or only the one with the ID `only`,
    /// with at most `limit` changes per function.
    static func paths(
        of report: RevisionFlowDeltaReport,
        noise: FlowNoisePolicy,
        only: StableID? = nil,
        limit: Int? = nil
    ) -> FlowPathDeltaReport {
        var options = FlowPathOptions()
        if let limit {
            options.maximumPathChanges = limit
        }
        let shown = FlowNoiseFilter.apply(noise, to: report)
        guard let only else {
            return FlowPathDeltaReport(report: shown, options: options)
        }
        return FlowPathDeltaReport(
            base: shown.base,
            target: shown.target,
            functions: shown.functionDeltas.filter { $0.id == only }
                .map { FlowPathDelta(function: $0, options: options) }
        )
    }
}

/// Finds what a feature subcommand's arguments name in a report, as `explain` does.
enum FeatureLookup {
    /// The ID of the function delta `name` names, matched as `explain --function` matches it.
    static func functionID(
        named name: String,
        in report: RevisionFlowDeltaReport,
        noise: FlowNoisePolicy
    ) throws -> StableID {
        try explain(.function(name: name), in: report, options: FlowExplainOptions(noise: noise)).function.id
    }

    /// Explains `query`, turning a query that matches nothing or several things into a ``FeatureLookupError`` that
    /// lists the candidates.
    static func explain(
        _ query: FlowExplainQuery,
        in report: RevisionFlowDeltaReport,
        options: FlowExplainOptions
    ) throws -> FlowExplanation {
        do {
            return try FlowExplainer(report: report, options: options).explain(query)
        } catch let FlowExplainError.ambiguous(query, candidates) {
            let noun = candidates.contains { $0.nodeID != nil } ? "nodes" : "functions"
            throw FeatureLookupError(
                message: "\(query) matches \(candidates.count) \(noun):",
                details: candidates.map { candidate in
                    candidate.nodeID.map { "\(candidate.description) (--node \($0.rawValue))" }
                        ?? candidate.description
                }
            )
        } catch let FlowExplainError.notFound(query) {
            throw FeatureLookupError(message: "Nothing in the delta matches \(query).")
        }
    }
}
