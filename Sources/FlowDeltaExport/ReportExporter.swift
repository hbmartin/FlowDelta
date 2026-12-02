import FlowDeltaCore
import Foundation

public enum FlowDeltaExportFormat: String, Codable, CaseIterable, Sendable {
    case table
    case json
    case mermaid
    case markdown
}

public enum FlowDeltaExportError: Error, Equatable {
    case stringEncoding
}

public struct FlowDeltaReportExporter: Sendable {
    public init() {}

    public func render(_ report: RevisionFlowDeltaReport, format: FlowDeltaExportFormat) throws -> String {
        try render(report, format: format, options: .default)
    }

    public func render(
        _ report: RevisionFlowDeltaReport,
        format: FlowDeltaExportFormat,
        options: FlowDeltaExportOptions
    ) throws -> String {
        let context = ExportContext(report: report, options: options)
        switch format {
        case .table:
            return table(context)
        case .json:
            return try encode(FlowDeltaJSONDocument(report: context.report, walkthrough: context.walkthrough))
        case .mermaid:
            return mermaid(context.report)
        case .markdown:
            return markdown(context)
        }
    }

    /// The bare report as JSON, with `schemaVersion` at its top level.
    public func json(_ report: RevisionFlowDeltaReport) throws -> String {
        try encode(FlowDeltaJSONDocument(report: report))
    }

    private func encode(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        guard let rendered = String(data: data, encoding: .utf8) else {
            throw FlowDeltaExportError.stringEncoding
        }
        return rendered + "\n"
    }

    public func table(_ report: RevisionFlowDeltaReport) -> String {
        table(ExportContext(report: report, options: .default))
    }

    func table(_ context: ExportContext) -> String {
        let report = context.report
        let kinds = context.sections.map { $0.entries.map(\.change.kind) }
        let table = TextTable(
            header: ["CHANGE", "ENTITY", "PATH", "CONFIDENCE"],
            sections: context.sections.map { section in
                TextTable.Section(heading: section.heading, rows: section.entries.map { entry in
                    let entity = entry.change.new ?? entry.change.old
                    return [
                        entry.change.kind.rawValue.uppercased(),
                        entity?.qualifiedName ?? "<unknown>",
                        entity?.path ?? entry.file.path,
                        confidenceLabel(entry.change.confidence)
                    ]
                })
            },
            maximumWidth: context.options.maximumWidth,
            truncationOrder: [2, 1]
        )
        var lines = table.lines { cell in
            cell.column == 0 ? context.options.style.paint(cell.text, for: kinds[cell.section][cell.row]) : cell.text
        }
        lines.append("")
        lines.append(summary(report))
        lines.append(contentsOf: context.notes)
        for function in context.functions where function.nodes.contains(where: { $0.state != .retained }) {
            let classifications = function.classifications.map(\.humanReadable).joined(separator: ", ")
            lines.append(
                "• \(function.displayName): "
                    + stateSummary(function)
                    + (classifications.isEmpty ? "" : " • \(classifications)")
            )
        }
        if let walkthrough = context.walkthrough {
            lines.append("")
            lines.append("Walkthrough:")
            lines
                .append(contentsOf: walkthrough.enumerated().map { "  \($0 + 1). \($1.functionName): \($1.narration)" })
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public func mermaid(_ report: RevisionFlowDeltaReport) -> String {
        var lines = ["flowchart TD"]
        for function in report.functionDeltas {
            let graph = ExportGraph(function)
            let functionID = mermaidID(function.id)
            lines.append("  subgraph \(functionID)[\"\(escapeMermaid(function.displayName))\"]")
            for node in graph.nodes {
                let shape = node.node.kind == .condition ? "{\"\(escapeMermaid(node.node.label))\"}" : "[\"\(escapeMermaid(node.node.label))\"]"
                lines.append("    \(mermaidID(node.id))\(shape):::\(node.state.rawValue)")
            }
            for edge in graph.edges {
                let label = edge.edge.label.map { "|\"\(escapeMermaid($0))\"|" } ?? ""
                let connector = edge.edge.kind == .dataDependency ? "-.->" : "-->"
                lines.append(
                    "    \(mermaidID(edge.source)) \(connector)\(label) \(mermaidID(edge.target))"
                )
            }
            lines.append("  end")
        }
        lines.append(contentsOf: [
            "  classDef added fill:#d8ecd0,stroke:#3f7d3b,color:#172515",
            "  classDef removed fill:#f2d1ca,stroke:#9d4036,color:#351512",
            "  classDef modified fill:#f6e6a9,stroke:#a17b16,color:#382c08",
            "  classDef affected fill:#ded5ef,stroke:#72539a,color:#261b35",
            "  classDef retained fill:#dce7f1,stroke:#6b7e91,color:#202830"
        ])
        return lines.joined(separator: "\n") + "\n"
    }

    public func markdown(_ report: RevisionFlowDeltaReport) -> String {
        markdown(ExportContext(report: report, options: .default))
    }

    func markdown(_ context: ExportContext) -> String {
        let report = context.report
        var lines = [
            "# FlowDelta report",
            "",
            "\(code(report.base.value)) → \(code(report.target.value))",
            "",
            summary(report),
            ""
        ]
        if !context.notes.isEmpty {
            lines.append(contentsOf: context.notes.map { "> \($0)" } + [""])
        }
        lines.append(contentsOf: ["## Entity triage", ""])
        for (index, section) in context.sections.enumerated() {
            if let heading = section.heading {
                lines.append(contentsOf: (index == 0 ? [] : [""]) + ["### \(heading)", ""])
            }
            lines.append(contentsOf: ["| Change | Entity | Path | Confidence |", "| --- | --- | --- | --- |"])
            for entry in section.entries {
                let (file, change) = (entry.file, entry.change)
                let entity = change.new ?? change.old
                lines.append(
                    "| \(change.kind.rawValue) | \(tableCode(entity?.qualifiedName ?? "<unknown>")) | \(tableCode(entity?.path ?? file.path)) | \(confidenceLabel(change.confidence)) |"
                )
            }
        }
        lines.append(contentsOf: ["", "## Control-flow delta", "", "```mermaid"])
        lines.append(contentsOf: mermaid(report).split(separator: "\n").map(String.init))
        lines.append("```")
        lines.append("")
        let bases = Set(report.functionDeltas.flatMap { delta in
            delta.nodes.flatMap { $0.causality.map(\.basis.rawValue) }
        }).sorted()
        if !bases.isEmpty {
            lines.append("Affected nodes in this report use the **\(bases.joined(separator: " + ")) context** basis.")
            lines.append("")
        }
        if let walkthrough = context.walkthrough {
            lines.append(contentsOf: ["## Walkthrough", ""])
            lines.append(contentsOf: walkthrough.enumerated().map { index, step in
                "\(index + 1). **\(code(step.functionName))** — \(step.narration)"
            })
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private func summary(_ report: RevisionFlowDeltaReport) -> String {
        "Summary: \(report.files.count) source file(s), \(report.count(of: .added)) added, \(report.count(of: .removed)) removed, \(report.count(of: .modified)) modified, \(report.count(of: .moved)) moved, \(report.count(of: .renamed)) renamed."
    }

    private func stateSummary(_ function: FunctionFlowDelta) -> String {
        [DeltaState.added, .removed, .modified, .affected]
            .map { "\(function.count(of: $0)) \($0.rawValue)" }
            .joined(separator: ", ")
    }

    private func confidenceLabel(_ confidence: MatchConfidence?) -> String {
        guard let confidence else { return "—" }
        return "\(confidence.tier.rawValue) \(Int((confidence.score * 100).rounded()))%"
    }

    private func mermaidID(_ id: StableID) -> String {
        "fd_" + String(StableDigest.fnv1a64(id.rawValue), radix: 16)
    }

    private func escapeMermaid(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\n", with: " ")
    }

    /// A Markdown code span as `FlowWalkthrough.code` writes one: newlines become spaces, the backtick fence is longer
    /// than any backtick run in `text`, and `text` is padded when it starts or ends with a backtick.
    private func code(_ text: String) -> String {
        let text = text.replacingOccurrences(of: "\n", with: " ")
        var longest = 0
        var run = 0
        for character in text {
            run = character == "`" ? run + 1 : 0
            longest = max(longest, run)
        }
        let fence = String(repeating: "`", count: longest + 1)
        let padded = text.hasPrefix("`") || text.hasSuffix("`") ? " \(text) " : text
        return fence + padded + fence
    }

    /// A code span for a table cell, whose pipes are escaped even inside the span.
    private func tableCode(_ text: String) -> String {
        code(text).replacingOccurrences(of: "|", with: "\\|")
    }
}

private extension FlowChangeClassification {
    var humanReadable: String {
        switch self {
        case .guardInserted: "guard inserted"
        case .conditionChanged: "condition changed"
        case .earlyReturnAdded: "early return added"
        case .branchAdded: "branch added"
        case .branchRemoved: "branch removed"
        case .loopChanged: "loop changed"
        case .errorPathAdded: "error path added"
        }
    }
}

private struct ExportNode {
    let id: StableID
    let node: FlowNode
    let state: DeltaState
}

private struct ExportEdge {
    let source: StableID
    let target: StableID
    let edge: FlowEdge
}

private struct ExportGraph {
    let nodes: [ExportNode]
    let edges: [ExportEdge]

    init(_ delta: FunctionFlowDelta) {
        var oldToDelta: [StableID: StableID] = [:]
        var newToDelta: [StableID: StableID] = [:]
        nodes = delta.nodes.compactMap { nodeDelta in
            if let old = nodeDelta.old {
                oldToDelta[old.id] = nodeDelta.id
            }
            if let new = nodeDelta.new {
                newToDelta[new.id] = nodeDelta.id
            }
            guard let node = nodeDelta.new ?? nodeDelta.old else { return nil }
            return ExportNode(id: nodeDelta.id, node: node, state: nodeDelta.state)
        }.sorted { ($0.node.sourceOrder, $0.id) < ($1.node.sourceOrder, $1.id) }
        var projectedEdges: [ExportEdge] = delta.edges.compactMap { edgeDelta in
            guard let edge = edgeDelta.new ?? edgeDelta.old else { return nil }
            let mapping = edgeDelta.new == nil ? oldToDelta : newToDelta
            guard let source = mapping[edge.source], let target = mapping[edge.target] else { return nil }
            return ExportEdge(source: source, target: target, edge: edge)
        }
        projectedEdges += (delta.dataFlow?.edges ?? []).compactMap { edgeDelta in
            guard let edge = edgeDelta.new ?? edgeDelta.old else { return nil }
            let mapping = edgeDelta.new == nil ? oldToDelta : newToDelta
            guard let source = mapping[edge.definition], let target = mapping[edge.use] else { return nil }
            return ExportEdge(
                source: source,
                target: target,
                edge: FlowEdge(
                    id: edgeDelta.id,
                    source: edge.definition,
                    target: edge.use,
                    kind: .dataDependency,
                    label: edge.symbol
                )
            )
        }
        edges = projectedEdges.sorted { ($0.source, $0.target, $0.edge.id) < ($1.source, $1.target, $1.edge.id) }
    }
}
