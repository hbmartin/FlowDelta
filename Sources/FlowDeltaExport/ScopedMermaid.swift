import FlowDeltaCore
import Foundation

/// A Mermaid flowchart of what a report changed, small enough for a large report: each function's added, removed,
/// modified and affected nodes, the nodes within `contextHops` edges of them, and one `⋯ N unchanged` stub for each
/// connected run of the other nodes, joined to the drawn nodes by unlabeled edges.
///
/// The diagram opens with frontmatter that pins the dagre layout, which the default diagram
/// (``FlowDeltaReportExporter/mermaid(_:)``) does not write. Nodes keep the default diagram's IDs, shapes and state
/// classes, and stubs get a `collapsed` class. Labels are cut to `labelLimit` terminal columns (``DisplayWidth``),
/// whole grapheme clusters at a time, before they are escaped; escaping also covers Mermaid's `#…;` entity codes,
/// Markdown strings and every kind of line break, which the default diagram's does not. A function without changed
/// or affected nodes is left out, and the output depends only on the functions and the settings.
public struct ScopedMermaid: Sendable {
    /// Where a node goes in a scoped diagram.
    public enum Placement: Hashable, Sendable {
        /// The node is drawn.
        case shown
        /// The node joins the stub of its connected run of folded nodes.
        case folded
        /// The node joins the one stub of the function's nodes summarized with `id`. The stub is labeled `label`,
        /// from the first such node that gives one, or `⋯ N unchanged` when none does.
        case summarized(id: StableID, label: String?)
    }

    /// Where `node` of `function` goes, given `placement`, where scoping put it. Region collapse uses it to draw a
    /// region as one summary node.
    public typealias NodeFilter = @Sendable (
        _ node: FlowNodeDelta,
        _ function: FunctionFlowDelta,
        _ placement: Placement
    ) -> Placement

    /// How many edges from a changed or affected node, in either direction, an unchanged node is still drawn.
    public var contextHops: Int
    /// The widest a node or stub label is, in terminal columns.
    public var labelLimit: Int
    /// Overrides where nodes go, or nil to keep the scoping's placement.
    public var nodeFilter: NodeFilter?

    public init(contextHops: Int = 1, labelLimit: Int = 40, nodeFilter: NodeFilter? = nil) {
        self.contextHops = max(contextHops, 0)
        self.labelLimit = max(labelLimit, 1)
        self.nodeFilter = nodeFilter
    }

    /// The diagram for `report`'s function deltas as `options` orders them and shows their noise.
    public func render(_ report: RevisionFlowDeltaReport, options: FlowDeltaExportOptions = .default) -> String {
        render(ExportContext(report: report, options: options).functions)
    }

    /// The diagram for `functions` in the order given, as they are; apply a noise policy first to hide noise.
    public func render(_ functions: [FunctionFlowDelta]) -> String {
        var lines = ["---", "config:", "  layout: dagre", "---", "flowchart TD"]
        for function in functions {
            lines.append(contentsOf: subgraph(for: function))
        }
        lines.append(contentsOf: Self.classDefinitions)
        return lines.joined(separator: "\n") + "\n"
    }

    /// The default diagram's state classes, then the stub class.
    static let classDefinitions = [
        "  classDef added fill:#d8ecd0,stroke:#3f7d3b,color:#172515",
        "  classDef removed fill:#f2d1ca,stroke:#9d4036,color:#351512",
        "  classDef modified fill:#f6e6a9,stroke:#a17b16,color:#382c08",
        "  classDef affected fill:#ded5ef,stroke:#72539a,color:#261b35",
        "  classDef retained fill:#dce7f1,stroke:#6b7e91,color:#202830",
        "  classDef collapsed fill:#eef1f4,stroke:#8a96a3,color:#3b444d,stroke-dasharray:4 3"
    ]

    private func subgraph(for function: FunctionFlowDelta) -> [String] {
        let graph = ScopedMermaidGraph(function)
        let focus = graph.nodes.indices.filter { graph.nodes[$0].delta.state != .retained }
        guard !focus.isEmpty else { return [] }
        let scoped = graph.positions(within: contextHops, of: focus)
        let placements = graph.nodes.indices.map { position in
            let placement: Placement = scoped.contains(position) ? .shown : .folded
            return nodeFilter?(graph.nodes[position].delta, function, placement) ?? placement
        }
        let layout = BoxLayout(graph: graph, placements: placements)
        var lines = ["  subgraph \(Self.mermaidID(function.id))[\"\(Self.escape(function.displayName))\"]"]
        lines.append(contentsOf: layout.boxes.map { box in
            "    " + mermaidID(of: box, in: function) + shape(of: box, in: graph)
        })
        lines.append(contentsOf: layout.edges(of: graph).map { edge in
            let label = edge.label.map { "|\"\(Self.escape($0))\"|" } ?? ""
            let source = mermaidID(of: layout.boxes[edge.source], in: function)
            let target = mermaidID(of: layout.boxes[edge.target], in: function)
            return "    \(source) \(edge.connector)\(label) \(target)"
        })
        lines.append("  end")
        return lines
    }

    private func mermaidID(of box: BoxLayout.Box, in function: FunctionFlowDelta) -> String {
        switch box.key {
        case .node:
            Self.mermaidID(box.firstID)
        case .run:
            Self.mermaidID(StableID(
                namespace: "mermaid-stub",
                components: [function.id.rawValue, box.firstID.rawValue]
            ))
        case let .summary(id):
            Self.mermaidID(StableID(namespace: "mermaid-summary", components: [function.id.rawValue, id.rawValue]))
        }
    }

    /// The node's shape, label and class: a condition as a rhombus, a stub as a stadium.
    private func shape(of box: BoxLayout.Box, in graph: ScopedMermaidGraph) -> String {
        guard case let .node(position) = box.key else {
            let retained = box.members.allSatisfy { graph.nodes[$0].delta.state == .retained }
            let count = "⋯ \(box.members.count) " + (retained ? "unchanged" : "nodes")
            return "([\"\(label(box.label ?? count))\"]):::collapsed"
        }
        let node = graph.nodes[position]
        let text = "\"\(label(node.node.label))\""
        let shape = node.node.kind == .condition ? "{\(text)}" : "[\(text)]"
        return "\(shape):::\(node.delta.state.rawValue)"
    }

    private func label(_ text: String) -> String {
        Self.escape(DisplayWidth.truncate(String(text.map { $0.isNewline ? " " : $0 }), toWidth: labelLimit))
    }

    static func mermaidID(_ id: StableID) -> String {
        "fd_" + StableDigest.hex(id.rawValue)
    }

    /// `value` as the text of a quoted Mermaid label: every line break (`\r\n`, `\r`, U+2028 and the rest) as a
    /// space; `&`, `"`, `<` and `>` as HTML entities, as the default diagram writes them; `#` as `#35;`, so that text
    /// such as `#9829;` is not read as a Mermaid entity code; and a leading backtick as `#96;`, so that a label
    /// such as `` `x` `` is not read as a Markdown string.
    ///
    /// The default diagram (``FlowDeltaReportExporter/mermaid(_:)``) escapes only `&`, `"`, `<`, `>` and `\n`,
    /// and its output is pinned by a golden file.
    static func escape(_ value: String) -> String {
        let escaped = String(value.map { $0.isNewline ? " " : $0 })
            .replacingOccurrences(of: "#", with: "#35;")
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return escaped.hasPrefix("`") ? "#96;" + escaped.dropFirst() : escaped
    }
}

/// The boxes a scoped function diagram draws, in the order of their first nodes, and which box draws each node.
private struct BoxLayout {
    enum Key: Hashable {
        /// A drawn node, by position.
        case node(Int)
        /// A folded run, by its first position.
        case run(Int)
        /// A summary, by its ID.
        case summary(StableID)
    }

    struct Box {
        let key: Key
        /// The first member's node delta ID.
        let firstID: StableID
        var members: [Int]
        var label: String?
    }

    struct Edge: Hashable {
        let source: Int
        let target: Int
        let connector: String
        let label: String?
    }

    private(set) var boxes: [Box] = []
    /// The box that draws each position.
    private var boxOf: [Int] = []

    init(graph: ScopedMermaidGraph, placements: [ScopedMermaid.Placement]) {
        let folded = Set(placements.indices.filter { placements[$0] == .folded })
        let runs = graph.runs(of: folded)
        var boxByKey: [Key: Int] = [:]
        for position in graph.nodes.indices {
            let (key, label): (Key, String?) = switch placements[position] {
            case .shown: (.node(position), nil)
            case .folded: (.run(runs[position] ?? position), nil)
            case let .summarized(id, label): (.summary(id), label)
            }
            if let index = boxByKey[key] {
                boxes[index].members.append(position)
                boxes[index].label = boxes[index].label ?? label
                boxOf.append(index)
            } else {
                boxByKey[key] = boxes.count
                boxOf.append(boxes.count)
                boxes.append(Box(key: key, firstID: graph.nodes[position].delta.id, members: [position], label: label))
            }
        }
    }

    /// The edges between boxes, sorted by source and target box, without repeats or edges inside a stub. Only an
    /// edge between two drawn nodes keeps its label.
    func edges(of graph: ScopedMermaidGraph) -> [Edge] {
        var seen: Set<Edge> = []
        return graph.edges.compactMap { edge -> Edge? in
            let source = boxOf[edge.source]
            let target = boxOf[edge.target]
            let betweenNodes = boxes[source].isNode && boxes[target].isNode
            guard source != target || betweenNodes else { return nil }
            let connector = edge.kind == .dataDependency ? "-.->" : "-->"
            return Edge(source: source, target: target, connector: connector, label: betweenNodes ? edge.label : nil)
        }
        .sorted { ($0.source, $0.target, $0.connector, $0.label ?? "") < (
            $1.source,
            $1.target,
            $1.connector,
            $1.label ?? ""
        ) }
        .filter { seen.insert($0).inserted }
    }
}

private extension BoxLayout.Box {
    var isNode: Bool {
        if case .node = key {
            return true
        }
        return false
    }
}
