@preconcurrency import ArgumentParser
import FlowDeltaCore
import FlowDeltaExport

/// `flowdelta stack`: plans how to land a change as a stack of smaller branches, one per concern, bottom first, and
/// can write a script that creates them.
struct StackCommand: ContextualCommand {
    static let configuration = CommandConfiguration(
        commandName: "stack",
        abstract: "Plan a change as a stack of smaller branches, one per concern.",
        discussion: """
        Slices are numbered in landing order, bottom first; --merge and --move name them by those numbers, as \
        stack lists them without edits, or by the concern IDs its JSON lists. Only source files FlowDelta \
        analyzed are planned. --script writes a POSIX sh script, to standard output or --output, that creates one \
        branch per slice; flowdelta never runs it. The script needs a file-aligned plan and committed revisions, \
        refuses to run over uncommitted changes, and never pushes. Exit status: 0 on success, 1 on an error, a \
        slice or name that matches nothing or several, or a plan the script cannot follow, and 64 on a usage error.
        """
    )

    @Option(
        name: .long,
        parsing: .singleValue,
        help: ArgumentHelp("Merge these slices into one before planning. Repeatable.", valueName: "n,m[,…]")
    )
    var merge: [StackMergeArgument] = []

    @Option(
        name: .long,
        parsing: .singleValue,
        help: ArgumentHelp(
            "Move a changed entity, by qualified name or ID, into this slice before planning. Repeatable.",
            valueName: "name:n"
        )
    )
    var move: [StackMoveArgument] = []

    @Option(
        name: .long,
        help: """
        How slices divide changed files: files (whole files only), hunks, or mixed (whole files, and hunks for \
        files several slices change).
        """
    )
    var alignment: StackAlignmentArgument = .mixed

    @Option(name: .long, help: "Write a script that creates the branches with git or graphite, instead of the plan.")
    var script: StackScriptArgument?

    @Option(
        name: .long,
        help: ArgumentHelp("Name the script's branches <prefix>/<n>-<title> (default: stack).", valueName: "prefix")
    )
    var branchPrefix: String?

    @OptionGroup var output: FeatureOutputOptions

    @OptionGroup var source: FeatureReportOptions

    func validate() throws {
        if script == nil, branchPrefix != nil {
            throw ValidationError("--branch-prefix names the branches of a --script.")
        }
        if script != nil, output.format != nil {
            throw ValidationError("--script writes a shell script, so it takes no --format.")
        }
        if let branchPrefix, !FlowStackScriptRenderer.isValidBranchPrefix(branchPrefix) {
            throw ValidationError(Self.invalidPrefixMessage(branchPrefix))
        }
    }

    func run(context: CommandContext) throws {
        let writer = try output.writer(context: context)
        let report = try source.load(context: context, writesToFile: output.output != nil)
        let text = try report.lookUp(context: context) { try render(editedPlan(report)) }
        let closed = try writer.write(text)
        try report.exitIfAnalysisFailed(context: context)
        if closed {
            throw OutputWriterError.brokenPipe
        }
    }

    /// The script `--script` asks for, or else the plan in the output format. Markdown holds the text plan in a
    /// code block under a heading.
    func render(_ plan: FlowStackPlan) throws -> String {
        if let script {
            return try Self.script(for: plan, flavor: script.flavor, branchPrefix: branchPrefix)
        }
        let renderer = FlowStackPlanRenderer()
        return switch output.resolvedFormat {
        case .text: renderer.text(plan)
        case .markdown: "## Stack plan\n\n" + FeatureMarkdown.codeBlock(renderer.text(plan))
        case .json: try renderer.json(plan)
        }
    }

    /// The plan of `report` after the merges, then the moves. Slice numbers and names refer to the plan without
    /// edits, and edits follow the concerns earlier edits replaced. A move into a numbered slice joins the first of
    /// that slice's concerns an earlier move has not emptied.
    func editedPlan(_ report: RevisionFlowDeltaReport) throws -> FlowStackPlan {
        let division = alignment.alignment
        guard !merge.isEmpty || !move.isEmpty else {
            return FlowStackPlanner.plan(report, alignment: division)
        }
        var editing = FlowConcernEditing(report: report)
        let unedited = FlowStackPlanner.plan(editing.report, alignment: division)
        for edit in merge {
            try editing.merge(edit.slices.flatMap { try $0.concernIDs(in: unedited) })
        }
        for edit in move {
            let member = try edit.memberID(in: unedited)
            let destination = try edit.slice.moveDestination(in: unedited, after: editing, for: edit.member)
            try editing.move(member: member, to: destination)
        }
        return FlowStackPlanner.plan(editing.report, alignment: division)
    }

    private static func invalidPrefixMessage(_ prefix: String) -> String {
        "--branch-prefix \(prefix.isEmpty ? "\"\"" : prefix) does not make valid Git branch names."
    }

    /// The script that creates `plan`'s branches. A plan the script cannot follow is an error that says what to
    /// change; a prefix that makes invalid branch names is a usage error.
    static func script(for plan: FlowStackPlan, flavor: FlowStackScriptFlavor, branchPrefix: String?) throws -> String {
        let options = FlowStackScriptOptions(flavor: flavor, branchPrefix: branchPrefix ?? "stack")
        do {
            return try FlowStackScriptRenderer().render(plan, options: options)
        } catch .invalidBranchPrefix {
            throw ValidationError(invalidPrefixMessage(options.branchPrefix))
        } catch let .notFileAligned(files) {
            throw FeatureLookupError(
                message: FlowStackScriptError.notFileAligned(sharedFiles: files).description,
                details: [
                    "Run flowdelta stack without --script to see the slices, then join slices with --merge n,m or "
                        + "move an entity with --move name:n."
                ]
            )
        } catch {
            throw FeatureLookupError(message: error.description)
        }
    }
}
