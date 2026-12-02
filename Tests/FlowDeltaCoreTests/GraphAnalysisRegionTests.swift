@testable import FlowDeltaCore
import XCTest

final class GraphAnalysisRegionTests: XCTestCase {
    func testRegionShapeReportsEarlyExits() {
        // for item in items {                       h, join
        //     if item.isBad { return }              c, r
        //     if item.skip { continue }             c2, k
        //     process(item)                         q
        // }
        // switch mode { case .a: a; case .b: b; case .stop: return }   s, a, b, cr
        let graph = TestGraph.make(
            ["entry", "h", "join", "c", "r", "c2", "k", "q", "s", "a", "b", "cr", "after", "exit"],
            [
                ("entry", "h", .fallthrough),
                ("h", "c", .conditionTrue),
                ("h", "join", .conditionFalse),
                ("c", "r", .conditionTrue),
                ("c", "c2", .conditionFalse),
                ("r", "exit", .returnFlow),
                ("c2", "k", .conditionTrue),
                ("c2", "q", .conditionFalse),
                ("k", "h", .continueFlow),
                ("q", "h", .loopBack),
                ("join", "s", .fallthrough),
                ("s", "a", .switchCase),
                ("s", "b", .switchCase),
                ("s", "cr", .switchCase),
                ("a", "after", .breakFlow),
                ("b", "after", .breakFlow),
                ("cr", "exit", .returnFlow),
                ("after", "exit", .fallthrough)
            ]
        )
        let index = FlowGraphIndex(graph)
        func shape(_ names: [String], entry: String) -> FlowRegionShape {
            FlowRegionAnalysis.shape(of: Set(names.map(node)), entry: node(entry), in: index)
        }

        XCTAssertEqual(
            shape(["h", "c", "r", "c2", "k", "q"], entry: "h"),
            FlowRegionShape(
                isSingleEntry: true,
                continuationID: node("join"),
                earlyExitEdgeIDs: [graph.edge("r", "exit").id]
            )
        )
        XCTAssertEqual(
            shape(["c", "r"], entry: "c"),
            FlowRegionShape(
                isSingleEntry: true,
                continuationID: node("c2"),
                earlyExitEdgeIDs: [graph.edge("r", "exit").id]
            )
        )
        XCTAssertEqual(
            shape(["c2", "k"], entry: "c2"),
            FlowRegionShape(isSingleEntry: true, continuationID: node("q"), earlyExitEdgeIDs: [graph.edge("k", "h").id])
        )
        XCTAssertEqual(
            shape(["s", "a", "b", "cr"], entry: "s"),
            FlowRegionShape(
                isSingleEntry: true,
                continuationID: node("after"),
                earlyExitEdgeIDs: [graph.edge("cr", "exit").id]
            ),
            "Cases that end in break continue after the switch"
        )
        XCTAssertFalse(shape(["c", "r", "q"], entry: "c").isSingleEntry, "q is entered from c2")
        XCTAssertFalse(shape(["c", "r"], entry: "h").isSingleEntry, "The entry must be in the region")

        let noCompletion = TestGraph.make(
            ["entry", "c", "r1", "r2", "exit"],
            [
                ("entry", "c", .fallthrough),
                ("c", "r1", .conditionTrue),
                ("c", "r2", .conditionFalse),
                ("r1", "exit", .returnFlow),
                ("r2", "exit", .returnFlow)
            ]
        )
        XCTAssertEqual(
            FlowRegionAnalysis.shape(
                of: Set(["c", "r1", "r2"].map(node)),
                entry: node("c"),
                in: FlowGraphIndex(noCompletion)
            ),
            FlowRegionShape(
                isSingleEntry: true,
                continuationID: nil,
                earlyExitEdgeIDs: [noCompletion.edge("r1", "exit").id, noCompletion.edge("r2", "exit").id].sorted()
            )
        )
    }

    func testHammocksFallbackWhenRegionsAbsent() throws {
        let graph = TestGraph.guardLoopIf
        let analysis = FlowGraphAnalysis(graph)
        let regions = analysis.regions

        XCTAssertEqual(
            regions,
            FlowRegionAnalysis.hammocks(
                analysis.index,
                dominators: analysis.dominators,
                postDominators: analysis.postDominators
            )
        )
        XCTAssertEqual(regions.map(\.id), regions.map(\.id).sorted())
        let byEntry = Dictionary(uniqueKeysWithValues: regions.map { ($0.entryID, $0) })
        XCTAssertEqual(Set(byEntry.keys), Set(["g", "h", "i"].map(node)))

        let guardRegion = try XCTUnwrap(byEntry[node("g")])
        XCTAssertEqual(guardRegion.kind, .guard)
        XCTAssertEqual(guardRegion.ownerSyntaxID, node("g"), "Without syntax the owner is the entry node")
        XCTAssertEqual(guardRegion.nodeIDs, ["g", "r1"].map(node).sorted())
        XCTAssertEqual(guardRegion.continuationID, node("h"))
        XCTAssertEqual(guardRegion.earlyExitEdgeIDs, [graph.edge("r1", "exit").id])
        XCTAssertNil(guardRegion.parentID)

        let loopRegion = try XCTUnwrap(byEntry[node("h")])
        XCTAssertEqual(loopRegion.kind, .loop)
        XCTAssertEqual(loopRegion.nodeIDs, ["h", "i", "p"].map(node).sorted())
        XCTAssertEqual(loopRegion.continuationID, node("join"))
        XCTAssertEqual(loopRegion.earlyExitEdgeIDs, [])
        XCTAssertNil(loopRegion.parentID)

        let ifRegion = try XCTUnwrap(byEntry[node("i")])
        XCTAssertEqual(ifRegion.kind, .if)
        XCTAssertEqual(ifRegion.nodeIDs, ["i", "p"].map(node).sorted())
        XCTAssertEqual(ifRegion.continuationID, node("h"))
        XCTAssertEqual(ifRegion.parentID, loopRegion.id)

        // Recorded regions win over the fallback.
        let recorded = FlowRegion(
            id: node("recorded"),
            kind: .loop,
            ownerSyntaxID: node("for-statement"),
            entryID: node("h"),
            nodeIDs: ["h", "i", "p"].map(node),
            continuationID: node("join")
        )
        let withRegions = TestGraph.make(
            graph.nodes.map(\.id.rawValue),
            graph.edges.map { ($0.source.rawValue, $0.target.rawValue, $0.kind) },
            regions: [recorded]
        )
        XCTAssertEqual(FlowGraphAnalysis(withRegions).regions, [recorded])
        let empty = TestGraph.make(["entry", "exit"], [("entry", "exit", .fallthrough)], regions: [])
        XCTAssertEqual(FlowGraphAnalysis(empty).regions, [], "An empty recording is not replaced by hammocks")
    }

    func testHammocksFindSwitchesAndBranchesThatExitEarly() throws {
        // switch mode { case .a: a(); case .b: break }   s, ca, a, cb, j
        // if failed { return } else if retry { t() }    c, r, c2, t
        let graph = TestGraph.make(
            ["entry", "s", "ca", "a", "cb", "j", "c", "r", "c2", "t", "exit", "error"],
            [
                ("entry", "s", .fallthrough),
                ("s", "ca", .switchCase),
                ("s", "cb", .switchCase),
                ("ca", "a", .fallthrough),
                ("a", "j", .breakFlow),
                ("cb", "j", .breakFlow),
                ("j", "c", .fallthrough),
                ("c", "r", .conditionTrue),
                ("c", "c2", .conditionFalse),
                ("r", "exit", .returnFlow),
                ("c2", "t", .conditionTrue),
                ("c2", "exit", .conditionFalse),
                ("t", "exit", .fallthrough)
            ],
            syntax: ["s": "switch-statement"]
        )
        let regions = FlowGraphAnalysis(graph).regions
        let byEntry = Dictionary(uniqueKeysWithValues: regions.map { ($0.entryID, $0) })
        XCTAssertEqual(Set(byEntry.keys), Set(["s", "c", "c2"].map(node)))

        let switchRegion = try XCTUnwrap(byEntry[node("s")])
        XCTAssertEqual(switchRegion.kind, .switch)
        XCTAssertEqual(switchRegion.ownerSyntaxID, node("switch-statement"))
        XCTAssertEqual(switchRegion.nodeIDs, ["s", "ca", "a", "cb"].map(node).sorted())
        XCTAssertEqual(switchRegion.continuationID, node("j"))
        XCTAssertEqual(switchRegion.earlyExitEdgeIDs, [])

        // A graph cannot tell `else if` from a second `if`, so the first branch ends where the second starts.
        let first = try XCTUnwrap(byEntry[node("c")])
        XCTAssertEqual(first.kind, .if)
        XCTAssertEqual(first.nodeIDs, ["c", "r"].map(node).sorted())
        XCTAssertEqual(first.continuationID, node("c2"))
        XCTAssertEqual(first.earlyExitEdgeIDs, [graph.edge("r", "exit").id])
        let second = try XCTUnwrap(byEntry[node("c2")])
        XCTAssertEqual(second.nodeIDs, ["c2", "t"].map(node).sorted())
        XCTAssertEqual(second.continuationID, node("exit"), "A branch may continue at the function's exit")
        XCTAssertNil(second.parentID)
    }
}
