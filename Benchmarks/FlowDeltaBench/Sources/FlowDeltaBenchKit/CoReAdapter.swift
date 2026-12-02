import FlowDeltaAnalysis
import FlowDeltaCore
import Foundation

/// Scores FlowDelta's control and data dependence against CoRe's pairwise Python queries.
///
/// CoRe asks whether one line has transitive control dependence over another, and whether one variable instance
/// (a variable written on a line) has transitive data dependence over another, within one function. FlowDelta
/// answers from the function's flow graph: control dependence through `FlowGraphAnalysis`, and data dependence by
/// following def-use edges between named definitions. A line stands for the flow nodes
/// whose first source range starts on it; structural nodes stand for no line, except that the function's first
/// line also stands for the entry node, where FlowDelta defines the parameters.
public struct CoReAdapter: DatasetAdapter {
    public init() {}

    public func run(_ dataset: DatasetEntry, context: BenchContext) async throws -> DatasetResult {
        let root = try Self.archiveRoot(context.layout(for: dataset).artifactDirectory("archive"))
        let control = try context.limited(Self.queries(in: root, task: "control"))
        let data = try context.limited(Self.queries(in: root, task: "data"))
        var programs: [String: CoReProgram] = [:]
        var unresolved: Set<String> = []
        var controlCounts = BinaryCounts()
        var dataCounts = BinaryCounts()
        var unresolvedData = 0
        var misses: [String] = []
        for (query, isControl) in control.map({ ($0, true) }) + data.map({ ($0, false) }) {
            try Task.checkCancellation()
            let key = "\(query.codeFile)#\(query.functionName)@\(query.start)"
            if programs[key] == nil, !unresolved.contains(key) {
                if let program = CoReProgram(query: query, root: root, limits: context.limits) {
                    programs[key] = program
                } else {
                    unresolved.insert(key)
                }
            }
            let program = programs[key]
            let predicted = isControl
                ? (program?.controls(query.source, query.destination) ?? false)
                : program?.flows(query.source, query.destination)
            guard let predicted else {
                unresolvedData += 1
                continue
            }
            if isControl {
                controlCounts.record(predicted: predicted, actual: query.groundTruth)
            } else {
                dataCounts.record(predicted: predicted, actual: query.groundTruth)
            }
            if predicted != query.groundTruth {
                misses.append("\(predicted ? "false positive" : "false negative") \(query.taskID)")
            }
        }
        if !misses.isEmpty {
            context.log("core: \(misses.count) wrong answers, first \(min(misses.count, 10)): "
                + misses.prefix(10).joined(separator: ", "))
        }
        var metrics: [String: BenchMetric] = [:]
        Self.add(controlCounts, as: "control", to: &metrics)
        Self.add(dataCounts, as: "data", to: &metrics)
        if !data.isEmpty {
            metrics["data.resolutionRate"] = .rate(
                Double(dataCounts.total) / Double(data.count), direction: .higherIsBetter
            )
        }
        let noDataResolved = !data.isEmpty && dataCounts.total == 0
        return DatasetResult(
            status: noDataResolved ? .failed : .completed,
            message: noDataResolved ? "No CoRe data query resolved to named definitions." : nil,
            metrics: metrics,
            counts: [
                "controlQueries": control.count,
                "dataQueries": data.count,
                "unresolvedDataQueries": unresolvedData,
                "functions": programs.count + unresolved.count,
                "unresolvedFunctions": unresolved.count
            ]
        )
    }

    public func samples(_: DatasetEntry, context _: BenchContext, limit _: Int) async throws -> [BenchSample] {
        []
    }

    /// The directory that holds `raw_annotation` and `prompts`: the artifact directory itself, or the single
    /// top-level directory a release archive extracts into.
    static func archiveRoot(_ directory: URL) throws -> URL {
        let manager = FileManager.default
        if manager.fileExists(atPath: directory.appendingPathComponent("prompts").path) {
            return directory
        }
        let children = try manager.contentsOfDirectory(atPath: directory.path).sorted()
        for child in children where !child.hasPrefix(".") {
            let candidate = directory.appendingPathComponent(child, isDirectory: true)
            if manager.fileExists(atPath: candidate.appendingPathComponent("prompts").path) {
                return candidate
            }
        }
        throw ManifestError(problems: ["no CoRe prompts directory under \(directory.path)"])
    }

    /// The Python trace queries of one task, in file order.
    static func queries(in root: URL, task: String) throws -> [CoReQuery] {
        let file = root.appendingPathComponent("prompts/\(task)_Python_trace.jsonl")
        let text = try String(contentsOf: file, encoding: .utf8)
        let decoder = JSONDecoder()
        return try text.split(separator: "\n", omittingEmptySubsequences: true).map {
            let query = try decoder.decode(CoReQuery.self, from: Data($0.utf8))
            guard isContained(query.codeFile) else {
                throw ManifestError(problems: ["CoRe query \(query.taskID) names code_file '\(query.codeFile)', "
                        + "which is not a relative path inside the dataset"])
            }
            return query
        }
    }

    /// Whether `path` is relative and has no `..` component, so it names a file under the code directory.
    static func isContained(_ path: String) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        return !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\")
            && !components.contains { $0 == ".." || $0.isEmpty }
    }

    private static func add(_ counts: BinaryCounts, as task: String, to metrics: inout [String: BenchMetric]) {
        if let f1 = counts.f1 {
            metrics["\(task).f1"] = .rate(f1, direction: .higherIsBetter, summary: "\(task)-dependence F1")
        }
        if let precision = counts.precision {
            metrics["\(task).precision"] = .informational(precision, direction: .higherIsBetter)
        }
        if let recall = counts.recall {
            metrics["\(task).recall"] = .informational(recall, direction: .higherIsBetter)
        }
        if let accuracy = counts.accuracy {
            metrics["\(task).accuracy"] = .informational(accuracy, direction: .higherIsBetter)
        }
    }
}

/// A line, or a variable written on a line.
struct CoReEndpoint: Hashable, Decodable {
    let name: String?
    let line: Int

    init(name: String?, line: Int) {
        self.name = name
        self.line = line
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let line = try? container.decode(Int.self) {
            self.init(name: nil, line: line)
            return
        }
        var pair = try decoder.unkeyedContainer()
        try self.init(name: pair.decode(String.self), line: pair.decode(Int.self))
    }
}

/// One pairwise query of a CoRe trace prompt file.
struct CoReQuery: Decodable {
    let codeFile: String
    let functionName: String
    /// The function's first line, one-based.
    let start: Int
    let end: Int
    let source: CoReEndpoint
    let destination: CoReEndpoint
    let groundTruth: Bool
    let taskID: String

    enum CodingKeys: String, CodingKey {
        case codeFile = "code_file"
        case functionName = "funname"
        case start
        case end
        case source = "src"
        case destination = "dst"
        case groundTruth = "groundtruth"
        case taskID = "task_id"
    }
}

/// One analyzed CoRe function, indexed by one-based line.
struct CoReProgram {
    private let analysis: FlowGraphAnalysis
    private let nodesByLine: [Int: [StableID]]
    private let dataEdges: [StableID: [DataFlowEdge]]
    private let definitions: CoReDefinitions

    /// Analyzes the query's code file and finds its function, or returns nil when FlowDelta has no graph for it.
    init?(query: CoReQuery, root: URL, limits: AnalysisLimits) {
        let file = root.appendingPathComponent("raw_annotation/Python/code/\(query.codeFile)")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let snapshot = SourceSnapshot(
            path: query.codeFile,
            revision: RevisionIdentity("core"),
            language: .python,
            text: text
        )
        guard let source = try? SourceAnalyzer().analyze(snapshot, limits: limits) else { return nil }
        let candidates = source.entities.filter {
            $0.name == query.functionName && $0.range.start.line + 1 == query.start
        }
        guard let entity = candidates.min(by: { $0.id < $1.id }), let graph = source.graphs[entity.id] else {
            return nil
        }
        analysis = FlowGraphAnalysis(graph)
        // FlowDelta defines parameters at the entry node, and CoRe at the function's first line.
        var lines: [Int: [StableID]] = [query.start: [graph.entryID]]
        for node in graph.nodes where !node.isStructural {
            guard let first = node.sourceRanges.map(\.start.line).min() else { continue }
            lines[first + 1, default: []].append(node.id)
        }
        nodesByLine = lines
        dataEdges = Dictionary(grouping: source.dataGraphs[entity.id]?.edges ?? [], by: \.definition)
        definitions = CoReDefinitions(entity: entity, graph: graph)
    }

    /// Whether a node on the source line transitively controls a node on the destination line.
    func controls(_ source: CoReEndpoint, _ destination: CoReEndpoint) -> Bool {
        let controllers = Set(nodesByLine[source.line] ?? [])
        guard !controllers.isEmpty else { return false }
        return (nodesByLine[destination.line] ?? []).contains {
            !analysis.controlDependence.transitiveControllers(of: $0).isDisjoint(with: controllers)
        }
    }

    /// Follows named definitions through the inputs each destination variable reads.
    func flows(_ source: CoReEndpoint, _ destination: CoReEndpoint) -> Bool? {
        if let sourceName = source.name, let destinationName = destination.name {
            return definitions.flows(
                from: sourceName, at: nodesByLine[source.line] ?? [],
                to: destinationName, at: nodesByLine[destination.line] ?? [],
                edges: dataEdges
            )
        }
        if source.name != nil || destination.name != nil {
            return nil
        }
        let targets = Set(nodesByLine[destination.line] ?? [])
        guard !targets.isEmpty else { return false }
        var pending: [StableID] = []
        for definition in nodesByLine[source.line] ?? [] {
            for edge in dataEdges[definition] ?? [] where source.name == nil || edge.symbol == source.name {
                pending.append(edge.use)
            }
        }
        var visited: Set<StableID> = []
        while let node = pending.popLast() {
            guard visited.insert(node).inserted else { continue }
            if targets.contains(node) {
                return true
            }
            pending += (dataEdges[node] ?? []).map(\.use)
        }
        return false
    }
}
