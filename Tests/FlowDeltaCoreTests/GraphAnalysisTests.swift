@testable import FlowDeltaCore
import XCTest

final class GraphAnalysisTests: XCTestCase {
    func testIndexKeepsGraphOrderAndLeavesOutDataEdges() {
        let graph = TestGraph.make(
            ["entry", "a", "b", "exit"],
            [
                ("entry", "a", .fallthrough),
                ("a", "b", .conditionTrue),
                ("a", "exit", .conditionFalse),
                ("a", "b", .dataDependency),
                ("b", "exit", .fallthrough),
                ("b", "ghost", .fallthrough)
            ]
        )
        let index = FlowGraphIndex(graph)

        XCTAssertEqual(index.nodeIDs, ["entry", "a", "b", "exit"].map(node))
        XCTAssertEqual(index.successors(of: node("a")), ["b", "exit"].map(node))
        XCTAssertEqual(index.predecessors(of: node("exit")), ["a", "b"].map(node))
        XCTAssertEqual(index.outgoing(from: node("a")).map(\.kind), [.conditionTrue, .conditionFalse])
        XCTAssertEqual(index.incoming(to: node("b")).map(\.kind), [.conditionTrue])
        XCTAssertEqual(index.outgoing(from: node("b")).map(\.target), [node("exit")], "Unknown endpoints are left out")
        XCTAssertEqual(index.reversePostorder(from: node("entry")), ["entry", "a", "b", "exit"].map(node))
        XCTAssertEqual(index.reachable(from: node("b")), [node("b"), node("exit")])
        XCTAssertEqual(index.reachable(from: node("ghost")), [])

        let withData = FlowGraphIndex(graph) { _ in true }
        XCTAssertEqual(withData.incoming(to: node("b")).map(\.kind), [.conditionTrue, .dataDependency])
    }

    func testPostDominatorsUseVirtualSink() throws {
        // `entry → c`; `c` returns through `a`, throws through `b`, or stops at the dead end `d`.
        let graph = TestGraph.make(
            ["entry", "c", "a", "b", "d", "exit", "error"],
            [
                ("entry", "c", .fallthrough),
                ("c", "a", .conditionTrue),
                ("c", "b", .conditionFalse),
                ("c", "d", .switchCase),
                ("a", "exit", .returnFlow),
                ("b", "error", .throwFlow)
            ]
        )
        let analysis = FlowGraphAnalysis(graph)
        let post = analysis.postDominators
        let sink = DominatorTree.virtualSink

        XCTAssertEqual(post.direction, .postDominators)
        XCTAssertEqual(post.immediateDominator(of: node("a")), node("exit"))
        XCTAssertEqual(post.immediateDominator(of: node("b")), node("error"))
        XCTAssertEqual(post.immediateDominator(of: node("c")), sink, "Paths from c end at different sinks")
        XCTAssertEqual(post.immediateDominator(of: node("entry")), node("c"))
        for fed in ["exit", "error", "d"] {
            XCTAssertEqual(post.immediateDominator(of: node(fed)), sink, "\(fed) feeds the virtual sink")
        }
        XCTAssertNil(post.immediateDominator(of: sink))
        XCTAssertEqual(post.children(of: sink), ["c", "d", "exit", "error"].map(node))
        XCTAssertTrue(post.dominates(sink, node("entry")))
        XCTAssertTrue(post.dominates(node("c"), node("entry")))
        XCTAssertTrue(post.dominates(node("a"), node("a")))
        XCTAssertFalse(post.dominates(node("a"), node("c")))
        XCTAssertTrue(post.isReachable(sink))

        let forward = analysis.dominators
        XCTAssertEqual(forward.immediateDominator(of: node("exit")), node("a"))
        XCTAssertEqual(forward.children(of: node("c")), ["a", "b", "d"].map(node))
        XCTAssertFalse(forward.isReachable(sink))
        XCTAssertFalse(forward.dominates(sink, node("c")))

        // A loop that never exits is connected to the sink at its latch, the last node a search from the entry
        // finishes.
        let spinning = TestGraph.make(
            ["entry", "header", "latch", "exit"],
            [
                ("entry", "header", .fallthrough),
                ("header", "latch", .fallthrough),
                ("latch", "header", .loopBack)
            ]
        )
        let spin = DominatorTree(
            FlowGraphIndex(spinning),
            entryID: node("entry"),
            exitIDs: [node("exit")],
            direction: .postDominators
        )
        XCTAssertEqual(spin.immediateDominator(of: node("latch")), sink)
        XCTAssertEqual(spin.immediateDominator(of: node("header")), node("latch"))
        XCTAssertEqual(spin.immediateDominator(of: node("entry")), node("header"))
        XCTAssertEqual(spin.immediateDominator(of: node("exit")), sink)
        XCTAssertTrue(try spinning.nodes.allSatisfy { try XCTUnwrap(spin.isReachable($0.id)) })
    }

    func testControlDependenceOfNestedIfLoopGuard() {
        let graph = TestGraph.guardLoopIf
        let dependence = FlowGraphAnalysis(graph).controlDependence
        let guardPasses = graph.edge("g", "h")
        let guardFails = graph.edge("g", "r1")
        let nextItem = graph.edge("h", "i")
        let positive = graph.edge("i", "p")

        XCTAssertEqual(dependence.controllers(of: node("entry")), [])
        XCTAssertEqual(dependence.controllers(of: node("g")), [])
        XCTAssertEqual(dependence.controllers(of: node("r1")), [.init(controller: node("g"), edge: guardFails)])
        XCTAssertEqual(
            dependence.controllers(of: node("h")),
            [.init(controller: node("g"), edge: guardPasses), .init(controller: node("h"), edge: nextItem)],
            "A loop header depends on itself through its body edge"
        )
        XCTAssertEqual(dependence.controllers(of: node("join")), [.init(controller: node("g"), edge: guardPasses)])
        XCTAssertEqual(dependence.controllers(of: node("i")), [.init(controller: node("h"), edge: nextItem)])
        XCTAssertEqual(dependence.controllers(of: node("p")), [.init(controller: node("i"), edge: positive)])
        XCTAssertEqual(
            dependence.controllers(of: node("done")),
            [.init(controller: node("g"), edge: guardPasses)],
            "A statement after the loop depends on the early return, not on the loop's conditions"
        )

        XCTAssertEqual(dependence.dependents(of: node("g")), ["r1", "h", "join", "done"].map(node))
        XCTAssertEqual(dependence.dependents(of: node("g"), via: guardFails.id), [node("r1")])
        XCTAssertEqual(dependence.dependents(of: node("h")), ["h", "i"].map(node))
        XCTAssertEqual(dependence.dependents(of: node("p")), [])
        XCTAssertEqual(dependence.transitiveControllers(of: node("p")), Set(["i", "h", "g"].map(node)))
        XCTAssertEqual(dependence.transitiveControllers(of: node("g")), [])
        XCTAssertEqual(
            dependence.transitiveDependents(of: node("g")),
            Set(["r1", "h", "join", "done", "i", "p"].map(node))
        )
        XCTAssertEqual(dependence.transitiveDependents(of: node("g"), via: guardFails.id), [node("r1")])
        XCTAssertEqual(dependence.transitiveDependents(of: node("h"), via: nextItem.id), Set(["h", "i", "p"].map(node)))
    }

    func testImplicitTryEdgesAreNotBranches() throws {
        // let a = try load()              t1: falls through to c, or throws
        // if a { use() }                  c → u
        // after(); if bad { throw E }     after → x → th
        // defer { … }; try save()         t2: falls through to exit, or runs the defer copy d1 and throws
        let graph = TestGraph.make(
            ["entry", "t1", "c", "u", "after", "x", "th", "t2", "d1", "exit", "error"],
            [
                ("entry", "t1", .fallthrough),
                ("t1", "c", .fallthrough),
                ("t1", "error", .throwFlow),
                ("c", "u", .conditionTrue),
                ("c", "after", .conditionFalse),
                ("u", "after", .fallthrough),
                ("after", "x", .fallthrough),
                ("x", "th", .conditionTrue),
                ("x", "t2", .conditionFalse),
                ("th", "error", .throwFlow),
                ("t2", "exit", .fallthrough),
                ("t2", "d1", .deferredFlow),
                ("d1", "error", .throwFlow)
            ]
        )
        let analysis = FlowGraphAnalysis(graph)
        let dependence = analysis.controlDependence

        XCTAssertEqual(analysis.implicitExceptionEdgeIDs, [graph.edge("t1", "error").id, graph.edge("t2", "d1").id])
        XCTAssertEqual(dependence.controllers(of: node("c")), [])
        XCTAssertEqual(dependence.controllers(of: node("after")), [])
        XCTAssertEqual(dependence.controllers(of: node("u")).map(\.controller), [node("c")])
        XCTAssertEqual(dependence.controllers(of: node("th")).map(\.controller), [node("x")])
        XCTAssertEqual(dependence.controllers(of: node("t2")).map(\.controller), [node("x")])
        XCTAssertEqual(dependence.dependents(of: node("t1")), [])
        XCTAssertEqual(dependence.dependents(of: node("t2")), [])
        XCTAssertEqual(dependence.controllers(of: node("d1")), [], "Nodes reached only by implicit throws have none")
        XCTAssertEqual(analysis.postDominators.immediateDominator(of: node("t1")), node("c"))

        // Implicit throws still count for reachability and forward dominance.
        XCTAssertEqual(analysis.index.successors(of: node("t1")), ["c", "error"].map(node))
        XCTAssertTrue(analysis.dominators.isReachable(node("d1")))
        XCTAssertEqual(analysis.dominators.immediateDominator(of: node("error")), node("t1"))

        let strict = FlowGraphAnalysis(graph, options: .init(ignoresImplicitExceptions: false))
        XCTAssertEqual(strict.implicitExceptionEdgeIDs, [])
        XCTAssertEqual(strict.controlDependence.controllers(of: node("c")).map(\.controller), [node("t1")])
        XCTAssertEqual(
            strict.controlDependence.dependents(of: node("t1")),
            ["c", "after", "x", "error"].map(node),
            "Without the option every statement a try can skip depends on it, and so does the error exit"
        )
        XCTAssertEqual(
            try XCTUnwrap(strict.postDominators.immediateDominator(of: node("t1"))),
            DominatorTree.virtualSink
        )
    }
}

/// Small graphs written as node names in source order and edges between them.
enum TestGraph {
    /// A Swift-shaped function:
    ///
    ///     guard !items.isEmpty else { return }   // g, r1
    ///     for item in items {                     // h, join
    ///         if item > 0 { print(item) }         // i, p
    ///     }
    ///     done()                                  // done
    static let guardLoopIf = make(
        ["entry", "g", "r1", "h", "join", "i", "p", "done", "exit", "error"],
        [
            ("entry", "g", .fallthrough),
            ("g", "h", .conditionTrue),
            ("g", "r1", .conditionFalse),
            ("r1", "exit", .returnFlow),
            ("h", "join", .conditionFalse),
            ("h", "i", .conditionTrue),
            ("i", "p", .conditionTrue),
            ("i", "h", .loopBack),
            ("p", "h", .loopBack),
            ("join", "done", .fallthrough),
            ("done", "exit", .fallthrough)
        ],
        labels: ["g": "guard !items.isEmpty", "h": "for item in items", "i": "if item > 0"]
    )

    static func make(
        _ names: [String],
        _ edges: [(String, String, FlowEdgeKind)],
        labels: [String: String] = [:],
        syntax: [String: String] = [:],
        regions: [FlowRegion]? = nil
    ) -> ControlFlowGraph {
        let deciding: Set<FlowEdgeKind> = [.conditionTrue, .conditionFalse, .switchCase]
        let conditions = Set(edges.filter { deciding.contains($0.2) }.map(\.0))
        let nodes = names.enumerated().map { order, name in
            let kind: FlowNodeKind = switch name {
            case "entry": .entry
            case "exit": .exit
            case "error": .errorExit
            default: conditions.contains(name) ? .condition : .basicBlock
            }
            return FlowNode(
                id: node(name),
                kind: kind,
                label: labels[name] ?? name,
                syntaxIDs: syntax[name].map { [node($0)] } ?? [],
                sourceOrder: order
            )
        }
        let names = Set(names)
        return ControlFlowGraph(
            entityID: node("function"),
            nodes: nodes,
            edges: edges.map { FlowEdge(source: node($0.0), target: node($0.1), kind: $0.2) },
            entryID: node(names.contains("entry") ? "entry" : "n0"),
            exitID: node(names.contains("exit") ? "exit" : "n0"),
            errorExitID: node(names.contains("error") ? "error" : names.contains("exit") ? "exit" : "n0"),
            regions: regions
        )
    }

    /// A random graph whose first `reachableCount` nodes are reachable from `n0` through control edges.
    static func random(
        nodeCount: Int,
        reachableCount: Int,
        extraEdgeCount: Int,
        using generator: inout SplitMix64
    ) -> ControlFlowGraph {
        let control: [FlowEdgeKind] = FlowEdgeKind.allCases.filter { $0 != .dataDependency }
        var edges: [(String, String, FlowEdgeKind)] = []
        for target in 1 ..< max(1, reachableCount) {
            let source = generator.next(below: target)
            edges.append(("n\(source)", "n\(target)", control[generator.next(below: control.count)]))
        }
        for _ in 0 ..< extraEdgeCount {
            let source = generator.next(below: nodeCount)
            var target = generator.next(below: nodeCount)
            var kind = FlowEdgeKind.allCases[generator.next(below: FlowEdgeKind.allCases.count)]
            if source < reachableCount, target >= reachableCount {
                // Keep the unreachable nodes unreachable through control flow.
                kind = generator.next(below: 2) == 0 ? .dataDependency : kind
                target = kind == .dataDependency ? target : generator.next(below: max(1, reachableCount))
            }
            edges.append(("n\(source)", "n\(target)", kind))
        }
        return make((0 ..< nodeCount).map { "n\($0)" }, edges)
    }
}

/// A deterministic generator, so random graphs are the same on every run and platform.
struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }

    mutating func next(below bound: Int) -> Int {
        Int(next() % UInt64(max(1, bound)))
    }
}

func node(_ name: String) -> StableID {
    StableID(rawValue: name)
}

extension ControlFlowGraph {
    /// The first edge from `source` to `target`.
    func edge(_ source: String, _ target: String) -> FlowEdge {
        let source = StableID(rawValue: source)
        let target = StableID(rawValue: target)
        return edges.first { $0.source == source && $0.target == target }
            ?? FlowEdge(source: source, target: target, kind: .fallthrough)
    }
}
