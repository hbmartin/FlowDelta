@testable import FlowDeltaCore
import Foundation
import XCTest

final class M4ModelCompatibilityTests: XCTestCase {
    func testReportsWithoutM4FieldsDecode() throws {
        let decoder = JSONDecoder()
        let node = try decoder.decode(FlowNode.self, from: Data(Self.nodeJSON.utf8))
        XCTAssertEqual(node.id, StableID(rawValue: "flow:node"))
        XCTAssertEqual(node.kind, .basicBlock)
        XCTAssertNil(node.synthesis)
        XCTAssertFalse(node.isStructural)

        let graph = try decoder.decode(ControlFlowGraph.self, from: Data(Self.graphJSON.utf8))
        XCTAssertEqual(graph.nodes.map(\.id.rawValue), ["flow:entry", "flow:node", "flow:exit", "flow:error"])
        XCTAssertEqual(graph.edges.count, 2)
        XCTAssertNil(graph.regions)

        let link = try decoder.decode(CausalityLink.self, from: Data(Self.linkJSON.utf8))
        XCTAssertEqual(link.basis, .data)
        XCTAssertNil(link.symbol)
        XCTAssertNil(link.mechanism)

        let delta = try decoder.decode(FlowNodeDelta.self, from: Data(Self.nodeDeltaJSON.utf8))
        XCTAssertEqual(delta.state, .affected)
        XCTAssertEqual(delta.causality, [link])
        XCTAssertNil(delta.overwrittenDefinitions)
        XCTAssertEqual(delta.confluentSymbols, [])

        let dataFlow = try decoder.decode(DataFlowGraph.self, from: Data(Self.dataFlowJSON.utf8))
        XCTAssertEqual(dataFlow.edges.map(\.symbol), ["value"])
        XCTAssertNil(dataFlow.kills)
    }

    func testNilM4FieldsAreNotEncoded() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let entry = FlowNode(id: StableID(rawValue: "e"), kind: .entry, label: "Entry", sourceOrder: 0)
        let exit = FlowNode(id: StableID(rawValue: "x"), kind: .exit, label: "Exit", sourceOrder: 1)
        let graph = ControlFlowGraph(
            entityID: StableID(rawValue: "f"),
            nodes: [entry, exit],
            edges: [FlowEdge(source: entry.id, target: exit.id, kind: .fallthrough)],
            entryID: entry.id,
            exitID: exit.id,
            errorExitID: exit.id
        )
        let link = CausalityLink(triggerID: entry.id, affectedID: exit.id, basis: .control, explanation: "e")
        let delta = FlowNodeDelta(id: exit.id, old: exit, new: exit, state: .affected, causality: [link])
        let dataFlow = DataFlowGraph(
            entityID: graph.entityID,
            edges: [DataFlowEdge(symbol: "s", definition: entry.id, use: exit.id)]
        )

        let encoded = try [
            (encoder.encode(entry), ["synthesis", "isStructural"]),
            (encoder.encode(graph), ["synthesis", "regions"]),
            (encoder.encode(link), ["symbol", "mechanism"]),
            (encoder.encode(delta), ["synthesis", "symbol", "mechanism", "overwrittenDefinitions", "confluentSymbols"]),
            (encoder.encode(dataFlow), ["kills"])
        ].map { (text($0.0), $0.1) }

        for (json, keys) in encoded {
            for key in keys {
                XCTAssertFalse(json.contains("\"\(key)\""), "\(key) is encoded in \(json)")
            }
        }
        XCTAssertEqual(
            encoded[2].0,
            #"{"affectedID":"x","basis":"control","explanation":"e","triggerID":"e"}"#,
            "A 0.4 link without M4 fields encodes exactly as 0.3.6 did"
        )
    }

    func testM4FieldsRoundTripThroughJSON() throws {
        let owner = StableID(rawValue: "syntax:for")
        let join = FlowNode(
            id: StableID(rawValue: "join"),
            kind: .basicBlock,
            label: "after for",
            sourceOrder: 2,
            synthesis: FlowNodeSynthesis(role: "for-exit", ownerSyntaxID: owner)
        )
        XCTAssertTrue(join.isStructural)
        XCTAssertFalse(join.isSynthetic, "A synthesized join is structural but not an entry or exit")
        let region = FlowRegion(
            id: StableID(rawValue: "region"),
            kind: .loop,
            ownerSyntaxID: owner,
            entryID: StableID(rawValue: "b"),
            nodeIDs: [StableID(rawValue: "c"), StableID(rawValue: "b")],
            parentID: nil,
            continuationID: join.id,
            earlyExitEdgeIDs: [StableID(rawValue: "z"), StableID(rawValue: "y")]
        )
        XCTAssertEqual(region.nodeIDs.map(\.rawValue), ["b", "c"], "Region members are sorted")
        XCTAssertEqual(region.earlyExitEdgeIDs.map(\.rawValue), ["y", "z"])
        let graph = ControlFlowGraph(
            entityID: StableID(rawValue: "f"),
            nodes: [join],
            edges: [],
            entryID: join.id,
            exitID: join.id,
            errorExitID: join.id,
            regions: [region]
        )
        let link = CausalityLink(
            triggerID: join.id,
            affectedID: join.id,
            basis: .data,
            explanation: "e",
            symbol: "total",
            mechanism: .definitionChanged
        )
        let delta = FlowNodeDelta(
            id: join.id,
            old: join,
            new: join,
            state: .affected,
            causality: [link],
            overwrittenDefinitions: [OverwrittenDefinition(symbol: "total", overwrittenBy: [region.id, join.id])]
        )
        let dataFlow = DataFlowGraph(
            entityID: graph.entityID,
            edges: [],
            kills: [DataFlowKill(symbol: "total", definition: join.id, killer: region.id)]
        )

        try XCTAssertEqual(roundTrip(graph), graph)
        try XCTAssertEqual(roundTrip(delta), delta)
        try XCTAssertEqual(roundTrip(dataFlow), dataFlow)
        XCTAssertEqual(delta.overwrittenDefinitions?.first?.overwrittenBy.map(\.rawValue), ["join", "region"])
        XCTAssertEqual(delta.with(state: .retained, causality: []).overwrittenDefinitions, delta.overwrittenDefinitions)
    }

    func testCausalityMechanismCodesAsBareString() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let mechanisms: [CausalityMechanism] = [
            .controlDependence, .controlContext, .definitionChanged,
            .dependencyAdded, .dependencyRemoved, .dependencyChanged
        ]
        XCTAssertEqual(
            try text(encoder.encode(mechanisms)),
            #"["controlDependence","controlContext","definitionChanged","dependencyAdded","#
                + #""dependencyRemoved","dependencyChanged"]"#
        )
        let link = CausalityLink(
            triggerID: StableID(rawValue: "t"),
            affectedID: StableID(rawValue: "a"),
            basis: .control,
            explanation: "e",
            mechanism: .controlDependence
        )
        XCTAssertTrue(
            try text(encoder.encode(link)).contains(#""mechanism":"controlDependence""#)
        )

        let future = try JSONDecoder().decode([CausalityMechanism].self, from: Data(#"["loopCarried"]"#.utf8))
        XCTAssertEqual(future, [CausalityMechanism(rawValue: "loopCarried")])
        XCTAssertNotEqual(future.first, .controlDependence)
        XCTAssertThrowsError(try JSONDecoder().decode([CausalityMechanism].self, from: Data("[1]".utf8)))
    }

    func testConfluentSymbolsNeedTwoTriggers() {
        let affected = StableID(rawValue: "affected")
        func link(_ trigger: String, _ basis: AffectedBasis, _ symbol: String?) -> CausalityLink {
            CausalityLink(
                triggerID: StableID(rawValue: trigger),
                affectedID: affected,
                basis: basis,
                explanation: "e",
                symbol: symbol
            )
        }
        let delta = FlowNodeDelta(
            id: affected,
            old: nil,
            new: nil,
            state: .affected,
            causality: [
                link("b", .data, "total"),
                link("a", .data, "total"),
                link("a", .data, "count"),
                link("a", .data, "count"),
                link("a", .control, "flag"),
                link("b", .control, "flag"),
                link("a", .data, nil),
                link("b", .data, nil),
                link("c", .data, "average"),
                link("a", .data, "average"),
                link("b", .data, "average")
            ]
        )

        XCTAssertEqual(delta.confluentSymbols, ["average", "total"])
        XCTAssertEqual(delta.with(state: .retained, causality: []).confluentSymbols, [])
    }

    private func text(_ data: Data) -> String {
        String(bytes: data, encoding: .utf8) ?? ""
    }

    private func roundTrip<Value: Codable>(_ value: Value) throws -> Value {
        try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(value))
    }

    private static let nodeJSON = """
    {"id":"flow:node","kind":"basicBlock","label":"let value = 1","sourceRanges":[],"syntaxIDs":["syntax:a"],
     "sourceOrder":1}
    """

    private static let graphJSON = """
    {"entityID":"entity:f","entryID":"flow:entry","exitID":"flow:exit","errorExitID":"flow:error",
     "nodes":[
      {"id":"flow:entry","kind":"entry","label":"Entry","sourceRanges":[],"syntaxIDs":[],"sourceOrder":0},
      \(nodeJSON),
      {"id":"flow:exit","kind":"exit","label":"Exit","sourceRanges":[],"syntaxIDs":[],"sourceOrder":2},
      {"id":"flow:error","kind":"errorExit","label":"Error Exit","sourceRanges":[],"syntaxIDs":[],"sourceOrder":3}
     ],
     "edges":[
      {"id":"edge:1","source":"flow:entry","target":"flow:node","kind":"fallthrough"},
      {"id":"edge:2","source":"flow:node","target":"flow:exit","kind":"fallthrough","label":"done"}
     ]}
    """

    private static let linkJSON = """
    {"triggerID":"delta:t","affectedID":"delta:a","basis":"data","explanation":"The definition of value changed."}
    """

    private static let nodeDeltaJSON = """
    {"id":"delta:a","old":\(nodeJSON),"new":\(nodeJSON),"state":"affected","causality":[\(linkJSON)]}
    """

    private static let dataFlowJSON = """
    {"entityID":"entity:f","edges":[
      {"id":"data-edge:1","symbol":"value","definition":"flow:entry","use":"flow:node"}
    ]}
    """
}
