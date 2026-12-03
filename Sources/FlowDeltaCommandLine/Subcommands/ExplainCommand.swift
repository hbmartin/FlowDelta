@preconcurrency import ArgumentParser
import FlowDeltaCore
import FlowDeltaExport

/// `flowdelta explain`: explains why one node, function or source line is in a revision's flow delta.
struct ExplainCommand: ContextualCommand {
    static let configuration = CommandConfiguration(
        commandName: "explain",
        abstract: "Explain why a node, function or source line is in the flow delta.",
        discussion: """
        Give one of --node, --function or --at. Exit status: 0 on success, 1 on an error or a query that matches \
        nothing or more than one node or function (the candidates are listed on standard error), and 64 on a \
        usage error.
        """
    )

    @Option(
        name: .long,
        help: ArgumentHelp(
            "Explain the node with this ID: a node delta's, or its node's in the old or new graph.",
            valueName: "id"
        )
    )
    var node: String?

    @Option(
        name: .long,
        help: ArgumentHelp(
            "Explain this function: its qualified name, the name without parameters, or its last part.",
            valueName: "name"
        )
    )
    var function: String?

    @Option(
        name: .long,
        help: ArgumentHelp(
            "Explain the code on this 1-based line of a repository-relative file, read in the target unless only "
                + "the base has code there.",
            valueName: "path:line"
        )
    )
    var at: ExplainLocation?

    @Flag(help: "The side --at reads its line on.")
    var side: ExplainSide?

    @Flag(name: .long, help: "Add the changed paths through the node.")
    var paths = false

    @OptionGroup var coverage: CoverageOptions

    @OptionGroup var noise: FeatureNoiseOptions

    @OptionGroup var output: FeatureOutputOptions

    @OptionGroup var source: FeatureReportOptions

    func validate() throws {
        guard [node != nil, function != nil, at != nil].count(where: \.self) == 1 else {
            throw ValidationError("Give one of --node, --function or --at.")
        }
        if node?.isEmpty == true || function?.isEmpty == true {
            throw ValidationError("--node and --function need a value.")
        }
        if side != nil, at == nil {
            throw ValidationError("--base and --target choose the side of an --at line.")
        }
        if let at, at.hasColumn {
            throw ValidationError(
                "--at \(at.argument) has a column, which explain does not take. Give path:line, such as Shop.swift:4."
            )
        }
    }

    /// What the options ask to explain.
    var query: FlowExplainQuery {
        if let node {
            return .node(id: StableID(rawValue: node))
        }
        if let at {
            return .location(path: at.path, line: at.line, side: side?.side)
        }
        return .function(name: function ?? "")
    }

    func run(context: CommandContext) throws {
        let writer = try output.writer(context: context)
        let report = try source.load(context: context, writesToFile: output.output != nil)
        let explanation = try report.lookUp(context: context) { try explain(report, context: context) }
        let text = switch output.resolvedFormat {
        case .text: ExplanationRenderer().text(explanation)
        case .markdown: ExplanationRenderer().markdown(explanation)
        case .json: try ExplanationRenderer().json(explanation)
        }
        let closed = try writer.write(text)
        try report.exitIfAnalysisFailed(context: context)
        if closed {
            throw OutputWriterError.brokenPipe
        }
    }

    /// Explains ``query`` in `report` with the coverage and paths the options ask for. Paths are found only for the
    /// function the query resolves to, which is all an explanation reads.
    func explain(_ report: RevisionFlowDeltaReport, context: CommandContext) throws -> FlowExplanation {
        var options = FlowExplainOptions(noise: noise.noise)
        if paths {
            let functionID = try FeatureLookup.explain(query, in: report, options: options).function.id
            options.paths = PathsCommand.paths(of: report, noise: noise.noise, only: functionID)
        }
        if let applied = try coverage.coverage(for: report, noise: noise.noise, context: context) {
            options.coverage = applied.report
            options.coverageData = applied.data
        }
        return try FeatureLookup.explain(query, in: report, options: options)
    }
}

/// A `path:line` that `explain --at` names: a repository-relative path, without a leading `./`, and a 1-based line.
struct ExplainLocation: ExpressibleByArgument, Hashable {
    let path: String
    let line: Int
    /// The argument as given.
    let argument: String
    /// Whether the path ends in `:` and digits, as `path:line:column` does. `explain` takes no column, so its
    /// `validate()` rejects this.
    let hasColumn: Bool

    init?(argument: String) {
        guard let separator = argument.lastIndex(of: ":"),
              let line = Int(argument[argument.index(after: separator)...]),
              line >= 1
        else { return nil }
        var path = Substring(argument[..<separator])
        while path.hasPrefix("./") {
            path = path.dropFirst(2)
        }
        guard !path.isEmpty else { return nil }
        self.path = String(path)
        self.line = line
        self.argument = argument
        hasColumn = path.lastIndex(of: ":").map { colon in
            let digits = path[path.index(after: colon)...]
            return !digits.isEmpty && digits.allSatisfy(\.isASCIIDigit)
        } ?? false
    }
}

/// The side `explain --at` reads its line on: `--base` or `--target`.
enum ExplainSide: String, EnumerableFlag {
    case base
    case target

    var side: FlowExplainSide {
        switch self {
        case .base: .base
        case .target: .target
        }
    }

    static func help(for value: ExplainSide) -> ArgumentHelp? {
        switch value {
        case .base: "Read the --at line in the base revision."
        case .target: "Read the --at line in the target revision."
        }
    }
}
