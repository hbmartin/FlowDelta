/// How coverage is applied to a report.
public struct FlowCoverageOptions: Hashable, Sendable {
    /// The prefixes coverage paths carry, such as checkouts' absolute paths or Go module paths, each with the
    /// repository directory it stands for. See `CoveragePathResolver`.
    public var roots: [CoverageRoot]
    /// The prefix of the first root that stands for the repository's root, or nil without one. Setting it replaces
    /// `roots` with that one root, or with none for nil. Prefer `roots`, which this leaves the other roots out of.
    public var root: String? {
        get { CoveragePathResolver(roots: roots).root }
        set { roots = CoveragePathResolver(root: newValue).roots }
    }

    /// The noise to leave out: a change the policy hides needs no test.
    public var noise: FlowNoisePolicy

    public init(roots: [CoverageRoot], noise: FlowNoisePolicy = .showAll) {
        self.roots = roots
        self.noise = noise
    }

    /// Options with `root`, when given, as the one root, standing for the repository's root.
    public init(root: String? = nil, noise: FlowNoisePolicy = .showAll) {
        self.init(roots: CoveragePathResolver(root: root).roots, noise: noise)
    }

    public static let `default` = FlowCoverageOptions()
}

public extension FlowCoverageReport {
    /// Asks `provider` for the coverage of the changed target files, then applies it as
    /// `init(report:coverage:options:)` does.
    init(
        report: RevisionFlowDeltaReport,
        provider: any CoverageProviding,
        options: FlowCoverageOptions = .default
    ) throws {
        let changes = CoverageChanges(report: report, noise: options.noise)
        try self.init(
            report: report,
            changes: changes,
            coverage: provider.coverage(for: changes.paths),
            options: options
        )
    }

    /// Gives every added, modified and affected node on the target side a status from `coverage`, as
    /// `CoverageLineIndex.status(of:within:)` reads it among its function's target nodes.
    ///
    /// Structural nodes and nodes without source ranges are `notApplicable`. Nodes in a file no coverage path
    /// resolves to, or whose coverage names a line past the end of the target text, are `unknown`, and the file
    /// gets a diagnostic. Changes the noise policy hides are left out.
    init(report: RevisionFlowDeltaReport, coverage: CoverageData, options: FlowCoverageOptions = .default) {
        self.init(
            report: report,
            changes: CoverageChanges(report: report, noise: options.noise),
            coverage: coverage,
            options: options
        )
    }
}

extension FlowCoverageReport {
    private init(
        report: RevisionFlowDeltaReport,
        changes: CoverageChanges,
        coverage: CoverageData,
        options: FlowCoverageOptions
    ) {
        let resolution = CoveragePathResolver(roots: options.roots).resolve(changes.paths, in: coverage)
        var indexes: [String: CoverageLineIndex] = [:]
        var files: [CoveragePathMatch] = []
        var diagnostics = resolution.diagnostics
        for match in resolution.matches {
            guard let file = resolution.coverage(for: match.path) else { continue }
            if let last = file.lastRecordedLine, let text = changes.texts[match.path] {
                let lineCount = text.utf8.count { $0 == UInt8(ascii: "\n") } + 1
                if last >= lineCount {
                    diagnostics.append(.stale(
                        match.path,
                        coveragePaths: match.coveragePaths,
                        line: last,
                        lineCount: lineCount
                    ))
                    continue
                }
            }
            files.append(match)
            indexes[match.path] = CoverageLineIndex(file)
        }
        let functions = changes.functions.map { function in
            let index = indexes[function.path]
            let targetNodes = function.delta.nodes.compactMap(\.new)
            return FunctionCoverage(
                id: function.delta.id,
                name: function.delta.displayName,
                path: function.path,
                nodes: function.nodes.compactMap { delta in
                    guard let node = delta.new else { return nil }
                    let status = node.isStructural || node.sourceRanges.isEmpty
                        ? .notApplicable
                        : index?.status(of: node, within: targetNodes) ?? .unknown
                    return NodeCoverage(
                        id: delta.id,
                        state: delta.state,
                        status: status,
                        label: node.label,
                        line: node.sourceRanges.map(\.start.line).min()
                    )
                },
                entityID: function.delta.entityChange.entityID
            )
        }
        self.init(
            base: report.base,
            target: report.target,
            noise: options.noise,
            files: files,
            functions: functions,
            diagnostics: diagnostics
        )
    }
}

/// A report's changed target-side nodes, by function, as a noise policy shows them.
struct CoverageChanges {
    struct Function {
        let delta: FunctionFlowDelta
        /// The target path.
        let path: String
        /// The added, modified and affected nodes with a target side.
        let nodes: [FlowNodeDelta]
    }

    /// The functions with at least one changed target-side node, in report order.
    let functions: [Function]
    /// The target paths with a changed node that coverage can speak for, sorted.
    let paths: [String]
    /// The target text of each target path, from the file whose functions carry the path.
    let texts: [String: String]

    init(report: RevisionFlowDeltaReport, noise: FlowNoisePolicy) {
        var functions: [Function] = []
        var texts: [String: String] = [:]
        var paths: Set<String> = []
        for file in report.files {
            for delta in file.functionDeltas {
                let path = delta.entityChange.new?.path ?? file.path
                let nodes = FlowNoiseFilter.apply(noise, to: delta).function.nodes.filter { node in
                    node.new != nil && [.added, .modified, .affected].contains(node.state)
                }
                guard !nodes.isEmpty else { continue }
                functions.append(Function(delta: delta, path: path, nodes: nodes))
                if texts[path] == nil {
                    texts[path] = file.comparison.new?.text
                }
                if nodes.contains(where: { $0.new.map { !$0.isStructural && !$0.sourceRanges.isEmpty } ?? false }) {
                    paths.insert(path)
                }
            }
        }
        self.functions = functions
        self.paths = paths.sorted()
        self.texts = texts
    }
}
