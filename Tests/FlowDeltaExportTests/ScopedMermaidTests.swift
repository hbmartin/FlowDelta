import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class ScopedMermaidTests: XCTestCase {
    private typealias Fixture = InteropFixture

    func testFrontmatterPinsTheDagreLayout() {
        let value = ScopedMermaid().render(chainReport(length: 9, changed: [4]))

        XCTAssertTrue(value.hasPrefix("---\nconfig:\n  layout: dagre\n---\nflowchart TD\n"), value)
        XCTAssertTrue(value
            .hasSuffix("classDef collapsed fill:#eef1f4,stroke:#8a96a3,color:#3b444d,stroke-dasharray:4 3\n"))
    }

    func testShowsChangedNodesWithOneHopOfContextAndStubsTheRest() {
        let lines = body(of: ScopedMermaid().render(chainReport(length: 9, changed: [4])))

        XCTAssertEqual(lines.filter { $0.contains(":::") }.map(\.label), [
            "⋯ 3 unchanged", "s3", "s4", "s5", "⋯ 3 unchanged"
        ])
        XCTAssertEqual(lines.filter { $0.contains(":::") }.map(\.state), [
            "collapsed", "retained", "modified", "retained", "collapsed"
        ])
        let ids = Dictionary(uniqueKeysWithValues: lines.filter { $0.contains(":::") }.enumerated().map {
            ($0.offset, $0.element.trimmingCharacters(in: .whitespaces).prefix { $0 != "[" && $0 != "(" })
        })
        XCTAssertEqual(lines.filter { $0.contains("-->") }.map { $0.trimmingCharacters(in: .whitespaces) }, [
            "\(ids[0]!) --> \(ids[1]!)",
            "\(ids[1]!) --> \(ids[2]!)",
            "\(ids[2]!) --> \(ids[3]!)",
            "\(ids[3]!) --> \(ids[4]!)"
        ])
    }

    func testContextHopsWidenOrNarrowTheScope() {
        let report = chainReport(length: 9, changed: [4])

        let none = body(of: ScopedMermaid(contextHops: 0).render(report)).filter { $0.contains(":::") }
        XCTAssertEqual(none.map(\.label), ["⋯ 4 unchanged", "s4", "⋯ 4 unchanged"])
        let two = body(of: ScopedMermaid(contextHops: 2).render(report)).filter { $0.contains(":::") }
        XCTAssertEqual(two.map(\.label), ["⋯ 2 unchanged", "s2", "s3", "s4", "s5", "s6", "⋯ 2 unchanged"])
    }

    func testLabelsAreTruncatedToTheLimitThenEscaped() {
        let change = Fixture.change(old: Fixture.entity("f", lines: 0 ... 9), new: Fixture.entity("f", lines: 0 ... 9))
        let function = Fixture.function(change, nodes: [
            Fixture.node("cond", .modified, line: 1, label: "if a < b && c > d", kind: .condition),
            Fixture.node("wide", .added, line: 2, label: "名前名前名前名前")
        ])
        let value = ScopedMermaid(labelLimit: 10).render(Fixture.report([change], functions: [function]))

        XCTAssertTrue(value.contains("{\"if a &lt; b …\"}:::modified"), value)
        XCTAssertTrue(value.contains("[\"名前名前…\"]:::added"), value)
    }

    func testLabelsEscapeEntitiesMarkdownStringsAndEveryLineBreak() {
        let change = Fixture.change(
            old: nil,
            new: Fixture.entity("`f` #1\r\nx", lines: 0 ... 9)
        )
        let edge = FlowEdgeDelta(
            id: StableID(rawValue: "edge"),
            old: nil,
            new: FlowEdge(
                source: StableID(rawValue: "new.a"),
                target: StableID(rawValue: "new.b"),
                kind: .conditionTrue,
                label: "`y`\u{2028}#2"
            ),
            state: .added
        )
        let nodes = [
            Fixture.node("a", .added, line: 1, label: "`code` #9829;\r\nnext\rthen\u{85}end"),
            Fixture.node("b", .added, line: 2, label: "a`b` &#35; \"q\"")
        ]
        let function = Fixture.function(change, nodes: nodes, edges: [edge])
        let value = ScopedMermaid().render(Fixture.report([change], functions: [function]))

        XCTAssertTrue(value.contains("[\"#96;f` #35;1 x()\"]"), value)
        XCTAssertTrue(value.contains("[\"#96;code` #35;9829; next then end\"]:::added"), value)
        XCTAssertTrue(value.contains("[\"a`b` &amp;#35;35; &quot;q&quot;\"]:::added"), value)
        XCTAssertTrue(value.contains("|\"#96;y` #35;2\"|"), value)
        XCTAssertFalse(value.contains("\r") || value.contains("\u{2028}") || value.contains("\u{85}"), value)
    }

    func testLargeFunctionsStaySmall() {
        let value = ScopedMermaid().render(chainReport(length: 150, changed: [40, 41, 120]))
        let lines = body(of: value)

        XCTAssertEqual(lines.count { $0.contains(":::") }, 10, value)
        XCTAssertEqual(lines.filter { $0.contains(":::collapsed") }.map(\.label), [
            "⋯ 39 unchanged", "⋯ 76 unchanged", "⋯ 28 unchanged"
        ])
        XCTAssertLessThan(value.count, 2500)
    }

    func testNodeFilterCanSummarizeAndShowNodes() {
        let region = StableID(rawValue: "region.head")
        let scoped = ScopedMermaid { node, _, placement in
            switch node.id.rawValue {
            case "s0", "s1", "s2": .summarized(id: region, label: "⋯ loop (3 unchanged)")
            case "s8": .shown
            default: placement
            }
        }
        let labels = body(of: scoped.render(chainReport(length: 9, changed: [4]))).filter { $0.contains(":::") }

        XCTAssertEqual(labels.map(\.label), ["⋯ loop (3 unchanged)", "s3", "s4", "s5", "⋯ 2 unchanged", "s8"])
    }

    func testFunctionsWithoutChangesAreLeftOut() {
        let quiet = Fixture.change(
            old: Fixture.entity("quiet", lines: 0 ... 9),
            new: Fixture.entity("quiet", lines: 0 ... 9)
        )
        let quietFunction = Fixture.function(quiet, nodes: [Fixture.node("q", .retained, line: 1)])
        let tidy = Fixture.change(
            old: Fixture.entity("tidy", lines: 20 ... 29),
            new: Fixture.entity("tidy", lines: 20 ... 29)
        )
        let tidyFunction = Fixture.function(tidy, nodes: [Fixture.node("t", .modified, line: 21, noise: .formatting)])
        let report = Fixture.report([quiet, tidy], functions: [quietFunction, tidyFunction])

        let all = ScopedMermaid().render(report)
        XCTAssertFalse(all.contains("quiet()"), all)
        XCTAssertTrue(all.contains("subgraph fd_") && all.contains("[\"tidy()\"]"), all)
        let hidden = ScopedMermaid().render(report, options: FlowDeltaExportOptions(noise: .hideFormatting))
        XCTAssertFalse(hidden.contains("subgraph"), hidden)
    }

    func testStubEdgesAreDeduplicatedAndDataEdgesStayDashed() {
        let change = Fixture.change(old: Fixture.entity("f", lines: 0 ... 9), new: Fixture.entity("f", lines: 0 ... 9))
        let data = DataFlowEdge(
            symbol: "x",
            definition: StableID(rawValue: "new.a"),
            use: StableID(rawValue: "new.c")
        )
        let function = FunctionFlowDelta(
            id: StableID(rawValue: "function.f"),
            entityChange: change,
            editScript: nil,
            oldGraph: nil,
            newGraph: nil,
            nodes: [
                Fixture.node("a", .retained, line: 1),
                Fixture.node("b", .retained, line: 2),
                Fixture.node("c", .modified, line: 3),
                Fixture.node("d", .retained, line: 4)
            ],
            edges: [
                Fixture.edge("a", "b"),
                Fixture.edge("b", "c"),
                Fixture.edge("a", "c", kind: .conditionTrue),
                Fixture.edge("c", "d")
            ],
            dataFlow: FunctionDataFlowDelta(
                oldGraph: nil,
                newGraph: DataFlowGraph(entityID: StableID(rawValue: "entity.f"), edges: [data]),
                edges: [DataFlowEdgeDelta(id: data.id, old: nil, new: data, state: .added)]
            )
        )
        let lines = body(of: ScopedMermaid(contextHops: 0).render(Fixture.report([change], functions: [function])))

        XCTAssertEqual(lines.filter { $0.contains(":::") }.map(\.label), ["⋯ 2 unchanged", "c", "⋯ 1 unchanged"])
        let edges = lines.filter { $0.contains("->") }
        XCTAssertEqual(edges.count, 3, "\(edges)")
        XCTAssertEqual(edges.count { $0.contains(" -.-> ") }, 1, "\(edges)")
        XCTAssertFalse(edges.contains { $0.contains("|") }, "Edges to a stub carry no label")
    }

    func testOutputIsDeterministic() {
        let report = chainReport(length: 40, changed: [3, 20, 21])
        let reversed = Fixture.report(report.entityChanges, functions: report.functionDeltas.map { function in
            Fixture.function(function.entityChange, nodes: function.nodes.reversed(), edges: function.edges.reversed())
        })

        XCTAssertEqual(ScopedMermaid().render(report), ScopedMermaid().render(reversed))
    }

    // MARK: Fixture

    /// One function whose nodes `s0` … form a chain of fallthrough edges, with the nodes at `changed` modified.
    private func chainReport(length: Int, changed: Set<Int>) -> RevisionFlowDeltaReport {
        let change = Fixture.change(
            old: Fixture.entity("chain", lines: 0 ... length),
            new: Fixture.entity("chain", lines: 0 ... length)
        )
        let nodes = (0 ..< length)
            .map { Fixture.node("s\($0)", changed.contains($0) ? .modified : .retained, line: $0) }
        let edges = (1 ..< length).map { Fixture.edge("s\($0 - 1)", "s\($0)") }
        return Fixture.report([change], functions: [Fixture.function(change, nodes: nodes, edges: edges)])
    }

    /// The lines between `flowchart TD` and the class definitions.
    private func body(of value: String) -> [String] {
        value.split(separator: "\n").map(String.init).filter { $0.hasPrefix("    ") }
    }
}

private extension String {
    /// The label of a node line such as `fd_1["label"]:::added`.
    var label: String {
        guard let open = firstIndex(of: "\""), let close = self[index(after: open)...].firstIndex(of: "\"") else {
            return ""
        }
        return String(self[index(after: open) ..< close])
    }

    /// The class of a node line.
    var state: String {
        components(separatedBy: ":::").last ?? ""
    }
}
