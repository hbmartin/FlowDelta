@testable import FlowDeltaCore
import XCTest

/// Path changes of hand-built deltas: what each kind of edit adds, removes, retargets or modifies.
final class PathDeltaTests: XCTestCase {
    private typealias Fixture = PathFixture

    private static let before = Fixture.Graph(
        names: ["entry", "a", "r", "exit", "error"],
        edges: [
            Fixture.edge("entry", "a", .fallthrough),
            Fixture.edge("a", "r", .fallthrough),
            Fixture.edge("r", "exit", .returnFlow, "return")
        ],
        labels: ["a": "var total = 0", "r": "return total"]
    )

    /// `guard !items.isEmpty else { return 0 }` inserted before the body.
    private static let guarded = Fixture.Graph(
        names: ["entry", "g", "r0", "a", "r", "exit", "error"],
        edges: [
            Fixture.edge("entry", "g", .fallthrough),
            Fixture.edge("g", "a", .conditionTrue, "passes"),
            Fixture.edge("g", "r0", .conditionFalse, "else"),
            Fixture.edge("r0", "exit", .returnFlow, "return"),
            Fixture.edge("a", "r", .fallthrough),
            Fixture.edge("r", "exit", .returnFlow, "return")
        ],
        labels: ["g": "guard !items.isEmpty", "r0": "return 0", "a": "var total = 0", "r": "return total"]
    )

    func testGuardAddedAddsItsElsePathAndModifiesThePathThroughIt() throws {
        let delta = FlowPathDelta(function: Fixture.function(old: Self.before, new: Self.guarded))

        XCTAssertEqual(delta.paths.map(\.kind), [.added, .modified])
        let added = try XCTUnwrap(delta.changes(.added).first)
        XCTAssertEqual(added.signature.start, Fixture.deltaID("entry"))
        XCTAssertTrue(added.signature.startsAtEntry)
        XCTAssertEqual(added.signature.described, ["g:else"])
        XCTAssertEqual(added.terminal, FlowPathTerminal(kind: .exit, lastStatementID: Fixture.deltaID("r0")))
        XCTAssertNil(added.oldSignature)
        XCTAssertEqual(added.steps.map(\.label), ["entry", "guard !items.isEmpty", "return 0", "exit"])
        XCTAssertEqual(added.steps.map(\.state), [.retained, .added, .added, .retained])
        XCTAssertEqual(Set(added.steps.map(\.presence)), [.new])

        let through = try XCTUnwrap(delta.changes(.modified).first)
        XCTAssertEqual(through.signature.described, ["g:passes"])
        XCTAssertEqual(through.oldSignature?.described, [], "The old path took no decision")
        XCTAssertEqual(through.terminal.lastStatementID, Fixture.deltaID("r"))
        XCTAssertNil(through.oldTerminal)
        XCTAssertEqual(
            through.steps.map { "\($0.label)@\($0.presence.rawValue)" },
            ["entry@both", "guard !items.isEmpty@new", "var total = 0@both", "return total@both", "exit@both"]
        )
        XCTAssertEqual(delta.pathCounts, FlowPathCounts(old: 1, new: 2))
        XCTAssertFalse(delta.truncated)
        XCTAssertEqual(delta.diagnostics, [])
    }

    func testRemovedBranchRemovesItsPath() throws {
        let old = Fixture.Graph(
            names: ["entry", "c", "r1", "r2", "exit", "error"],
            edges: [
                Fixture.edge("entry", "c", .fallthrough),
                Fixture.edge("c", "r1", .conditionTrue, "true"),
                Fixture.edge("c", "r2", .conditionFalse, "false"),
                Fixture.edge("r1", "exit", .returnFlow),
                Fixture.edge("r2", "exit", .returnFlow)
            ],
            labels: ["c": "if cached", "r1": "return cache", "r2": "return compute()"]
        )
        let new = Fixture.Graph(
            names: ["entry", "r2", "exit", "error"],
            edges: [Fixture.edge("entry", "r2", .fallthrough), Fixture.edge("r2", "exit", .returnFlow)],
            labels: ["r2": "return compute()"]
        )
        let delta = FlowPathDelta(function: Fixture.function(old: old, new: new))

        XCTAssertEqual(delta.paths.map(\.kind), [.removed, .modified])
        let removed = try XCTUnwrap(delta.changes(.removed).first)
        XCTAssertEqual(removed.signature.described, ["c:true"])
        XCTAssertEqual(removed.terminal.lastStatementID, Fixture.deltaID("r1"))
        XCTAssertEqual(Set(removed.steps.map(\.presence)), [.old])
        let kept = try XCTUnwrap(delta.changes(.modified).first)
        XCTAssertEqual(kept.signature.described, [])
        XCTAssertEqual(kept.oldSignature?.described, ["c:false"])
        XCTAssertEqual(kept.terminal.lastStatementID, Fixture.deltaID("r2"))
        XCTAssertEqual(delta.pathCounts, FlowPathCounts(old: 2, new: 1))
    }

    func testEarlyReturnThatNowThrowsIsRetargeted() throws {
        func graph(_ last: String, _ terminal: String, _ label: String) -> Fixture.Graph {
            Fixture.Graph(
                names: ["entry", "g", last, "w", "exit", "error"],
                edges: [
                    Fixture.edge("entry", "g", .fallthrough),
                    Fixture.edge("g", "w", .conditionTrue, "passes"),
                    Fixture.edge("g", last, .conditionFalse, "else"),
                    Fixture.edge(last, terminal, terminal == "exit" ? .returnFlow : .throwFlow),
                    Fixture.edge("w", "exit", .fallthrough)
                ],
                labels: ["g": "guard isValid", last: label, "w": "work()"]
            )
        }
        let delta = FlowPathDelta(function: Fixture.function(
            old: graph("r0", "exit", "return 0"),
            new: graph("t", "error", "throw Failure()")
        ))

        XCTAssertEqual(delta.paths.map(\.kind), [.retargeted], "The path that passes the guard did not change")
        let retargeted = try XCTUnwrap(delta.paths.first)
        XCTAssertEqual(retargeted.signature.described, ["g:else"])
        XCTAssertNil(retargeted.oldSignature)
        XCTAssertEqual(retargeted.terminal, FlowPathTerminal(kind: .errorExit, lastStatementID: Fixture.deltaID("t")))
        XCTAssertEqual(retargeted.oldTerminal, FlowPathTerminal(kind: .exit, lastStatementID: Fixture.deltaID("r0")))
        XCTAssertEqual(
            retargeted.steps.map { "\($0.label)@\($0.presence.rawValue)" },
            ["entry@both", "guard isValid@both", "return 0@old", "exit@old", "throw Failure()@new", "error@new"]
        )

        let paired = FlowPathDelta(function: Fixture.function(
            old: graph("last", "exit", "return 0"),
            new: graph("last", "error", "throw Failure()"),
            modified: ["last"]
        ))
        let change = try XCTUnwrap(paired.paths.first)
        XCTAssertEqual(change.terminal.lastStatementID, change.oldTerminal?.lastStatementID)
        XCTAssertEqual(
            FlowPathRouteText.route(of: change),
            "`guard isValid` else → `throw Failure()` → error exit (was `return 0`)"
        )
    }

    func testMergedStepsKeepTheNewOrderAndPlaceOneSidedSteps() {
        func merged(_ old: [Int], _ new: [Int]) -> [String] {
            FlowPathMatcher.merged(old: old, new: new).map { entry in
                switch (entry.old, entry.new) {
                case let (old?, new?): "\(old)=\(new)"
                case let (old?, nil): "old \(old)"
                case let (nil, new?): "new \(new)"
                case (nil, nil): "none"
                }
            }
        }

        XCTAssertEqual(merged([0, 1, 2], [0, 1, 2]), ["0=0", "1=1", "2=2"])
        XCTAssertEqual(merged([0, 5, 2], [0, 6, 2]), ["0=0", "old 1", "new 1", "2=2"])
        XCTAssertEqual(merged([0, 1, 2], [0, 2, 1]), ["0=0", "2=1", "1=2"], "A moved step takes the new order")
        XCTAssertEqual(merged([0, 3], [0, 4, 5]), ["0=0", "old 1", "new 1", "new 2"])
        XCTAssertEqual(merged([], [7, 1_000_000]), ["new 0", "new 1"], "Keys need not be small")
        XCTAssertEqual(merged([2_000_000], []), ["old 0"])
    }

    func testTerminalsEndAlikeByKindAndHeader() {
        let before = FlowPathTerminal(kind: .loopBack, headerID: Fixture.deltaID("h"), headerLabel: "for x in xs")
        let renamed = FlowPathTerminal(kind: .loopBack, headerID: Fixture.deltaID("h"), headerLabel: "for y in ys")

        XCTAssertTrue(before.endsLike(renamed))
        XCTAssertFalse(before.endsLike(FlowPathTerminal(kind: .exit)))
        XCTAssertFalse(before.endsLike(FlowPathTerminal(kind: .loopBack, headerID: Fixture.deltaID("g"))))
        XCTAssertTrue(
            FlowPathTerminal(kind: .exit, lastStatementID: Fixture.deltaID("a"))
                .endsLike(FlowPathTerminal(kind: .exit, lastStatementID: Fixture.deltaID("b"))),
            "The last statement does not decide how a path ends"
        )
    }

    func testStatementAppendedAtTheEndOfABranchModifiesItsPath() throws {
        let old = Fixture.Graph(
            names: ["entry", "c", "f", "exit", "error"],
            edges: [
                Fixture.edge("entry", "c", .fallthrough),
                Fixture.edge("c", "f", .conditionTrue, "true"),
                Fixture.edge("c", "exit", .conditionFalse, "false"),
                Fixture.edge("f", "exit", .fallthrough)
            ],
            labels: ["c": "if verbose", "f": "foo()"]
        )
        var new = old
        new.names.insert("b", at: 3)
        new.edges[3] = Fixture.edge("f", "b", .fallthrough)
        new.edges.append(Fixture.edge("b", "exit", .fallthrough))
        new.labels["b"] = "bar()"

        let delta = FlowPathDelta(function: Fixture.function(old: old, new: new))

        XCTAssertEqual(delta.paths.map(\.kind), [.modified], "Appending a statement is no retarget")
        let change = try XCTUnwrap(delta.paths.first)
        XCTAssertEqual(change.terminal.lastStatementID, Fixture.deltaID("b"))
        XCTAssertNil(change.oldTerminal)
    }

    func testTryGainingABranchModifiesItsPaths() {
        let old = Fixture.Graph(
            names: ["entry", "t", "u", "exit", "error"],
            edges: [
                Fixture.edge("entry", "t", .fallthrough),
                Fixture.edge("t", "u", .fallthrough),
                Fixture.edge("t", "error", .throwFlow, "throws"),
                Fixture.edge("u", "exit", .fallthrough)
            ],
            labels: ["t": "try foo()", "u": "done()"]
        )
        let new = Fixture.Graph(
            names: ["entry", "t", "a", "u", "exit", "error"],
            edges: [
                Fixture.edge("entry", "t", .fallthrough),
                Fixture.edge("t", "a", .conditionTrue, "true"),
                Fixture.edge("t", "u", .conditionFalse, "false"),
                Fixture.edge("t", "error", .throwFlow, "throws"),
                Fixture.edge("a", "u", .fallthrough),
                Fixture.edge("u", "exit", .fallthrough)
            ],
            labels: ["t": "if try foo()", "a": "log()", "u": "done()"]
        )

        let delta = FlowPathDelta(function: Fixture.function(old: old, new: new, modified: ["t"]))

        // The old path past `try foo()` becomes one of the new branches; the other branch is new.
        XCTAssertEqual(delta.paths.map(\.kind), [.added, .modified, .modified])
        XCTAssertEqual(delta.changes(.modified).map(\.signature.described), [["t:true"], ["t:throws"]])
        XCTAssertEqual(delta.changes(.modified).first?.oldSignature?.described, [])
    }

    func testParallelBranchesOfOneKindAreToldApart() throws {
        func graph(_ handlers: [String]) -> Fixture.Graph {
            Fixture.Graph(
                names: ["entry", "d"] + handlers + ["exit", "error"],
                edges: [Fixture.edge("entry", "d", .fallthrough)]
                    + handlers.map { Fixture.edge("d", $0, .catchFlow) }
                    + handlers.map { Fixture.edge($0, "exit", .fallthrough) }
            )
        }
        let function = Fixture.function(old: graph(["h1", "h2"]), new: graph(["k1", "k2"]))
        let lookup = FlowPathDeltaLookup(function)
        let paths = try FlowPathGraph(XCTUnwrap(function.newGraph), side: .new, lookup: lookup)
        let dispatch = try XCTUnwrap(paths.index.position(of: Fixture.graphID("new", "d")))
        let keys = paths.index.outgoingEdges[dispatch].map { paths.branchKeys[$0] }
        XCTAssertEqual(Set(keys).count, 2, "Two catch edges without labels still differ: \(keys)")

        let delta = FlowPathDelta(function: function)

        XCTAssertEqual(delta.paths.map(\.kind), [.added, .added, .removed, .removed], "Handlers were replaced")
    }

    func testLoopBodyChangeModifiesThePathsThroughTheBody() {
        let loop = Fixture.Graph(
            names: ["entry", "h", "b", "r", "exit", "error"],
            edges: [
                Fixture.edge("entry", "h", .fallthrough),
                Fixture.edge("h", "b", .conditionTrue, "next"),
                Fixture.edge("h", "r", .conditionFalse, "done"),
                Fixture.edge("b", "h", .loopBack, "repeat"),
                Fixture.edge("r", "exit", .returnFlow)
            ],
            labels: ["h": "for item in items", "b": "sum += item", "r": "return sum"]
        )
        let delta = FlowPathDelta(function: Fixture.function(old: loop, new: loop, modified: ["b"]))

        XCTAssertEqual(delta.paths.map(\.kind), [.modified, .modified])
        XCTAssertEqual(delta.paths.map(\.signature.start), [Fixture.deltaID("entry"), Fixture.deltaID("h")])
        XCTAssertEqual(delta.paths.map(\.signature.startsAtEntry), [true, false])
        for change in delta.paths {
            XCTAssertEqual(change.signature.described, ["h:next"])
            XCTAssertEqual(
                change.terminal,
                FlowPathTerminal(
                    kind: .loopBack,
                    headerID: Fixture.deltaID("h"),
                    headerLabel: "for item in items",
                    lastStatementID: Fixture.deltaID("b")
                )
            )
        }
        XCTAssertEqual(delta.pathCounts, FlowPathCounts(old: 4, new: 4), "Two paths from the entry, two per iteration")
    }

    func testNestedLoopsStartPathsAtEachHeader() {
        let loops = Fixture.Graph(
            names: ["entry", "h1", "h2", "x", "y", "exit", "error"],
            edges: [
                Fixture.edge("entry", "h1", .fallthrough),
                Fixture.edge("h1", "h2", .conditionTrue, "next"),
                Fixture.edge("h1", "exit", .conditionFalse, "done"),
                Fixture.edge("h2", "x", .conditionTrue, "next"),
                Fixture.edge("h2", "y", .conditionFalse, "done"),
                Fixture.edge("x", "h2", .loopBack, "repeat"),
                Fixture.edge("y", "h1", .loopBack, "repeat")
            ]
        )
        let delta = FlowPathDelta(function: Fixture.function(old: loops, new: loops, modified: ["x"]))

        XCTAssertEqual(delta.paths.map(\.kind), [.modified, .modified, .modified])
        XCTAssertEqual(delta.paths.map(\.signature.start), ["entry", "h1", "h2"].map(Fixture.deltaID))
        XCTAssertEqual(
            delta.paths.map(\.signature.described),
            [["h1:next", "h2:next"], ["h1:next", "h2:next"], ["h2:next"]]
        )
        XCTAssertEqual(Set(delta.paths.map(\.terminal.headerID)), [Fixture.deltaID("h2")])
        XCTAssertEqual(
            delta.pathCounts,
            FlowPathCounts(old: 8, new: 8),
            "Three from the entry and the outer header, two from the inner"
        )
    }

    func testIrreducibleEdgesAreCutLikeBackEdges() throws {
        // Two blocks that jump to each other, entered from either side.
        let tangle = Fixture.Graph(
            names: ["entry", "c", "a", "b", "exit", "error"],
            edges: [
                Fixture.edge("entry", "c", .fallthrough),
                Fixture.edge("c", "a", .conditionTrue),
                Fixture.edge("c", "b", .conditionFalse),
                Fixture.edge("a", "b", .fallthrough),
                Fixture.edge("b", "a", .conditionTrue),
                Fixture.edge("b", "exit", .conditionFalse)
            ]
        )
        let function = Fixture.function(old: tangle, new: tangle, modified: ["a"])
        let analysis = try FlowGraphAnalysis(XCTUnwrap(function.newGraph))
        XCTAssertEqual(analysis.loops.backEdgeIDs, [])
        XCTAssertEqual(analysis.loops.irreducibleEdgeIDs.count, 1)

        let delta = FlowPathDelta(function: function)

        // The search reaches `a` before `b`, so `b → a` is cut and `a` starts paths of its own. The paths through `a`
        // are c→a→b→a, c→a→b→exit, a→b→a and a→b→exit; c→b→exit and c→b→a pass no change.
        XCTAssertEqual(delta.paths.map(\.kind), [.modified, .modified, .modified, .modified])
        XCTAssertEqual(delta.paths.map(\.signature.start), ["entry", "entry", "a", "a"].map(Fixture.deltaID))
        XCTAssertEqual(delta.paths.map(\.terminal.kind), [.loopBack, .exit, .loopBack, .exit])
        XCTAssertEqual(Set(delta.paths.compactMap(\.terminal.headerID)), [Fixture.deltaID("a")])
        XCTAssertFalse(delta.truncated)
        XCTAssertEqual(delta.pathCounts, FlowPathCounts(old: 6, new: 6))
    }

    func testTryIsADecisionOnlyWhereThePathThrows() {
        let old = Fixture.Graph(
            names: ["entry", "t", "u", "exit", "error"],
            edges: [
                Fixture.edge("entry", "t", .fallthrough),
                Fixture.edge("t", "u", .fallthrough),
                Fixture.edge("t", "error", .throwFlow, "throws"),
                Fixture.edge("u", "exit", .fallthrough)
            ],
            labels: ["t": "let data = try load()", "u": "use(data)"]
        )
        let delta = FlowPathDelta(function: Fixture.function(old: old, new: old, modified: ["t"]))

        XCTAssertEqual(delta.paths.map(\.kind), [.modified, .modified])
        XCTAssertEqual(delta.paths.map(\.signature.described), [[], ["t:throws"]], "Running past a try is no decision")
        XCTAssertEqual(delta.paths.map(\.terminal.kind), [.exit, .errorExit])
    }

    func testLastStatementSkipsSynthesizedNodes() throws {
        var old = Self.before
        old.names.insert("join", at: 2)
        old.synthesized = ["join"]
        old.edges = [
            Fixture.edge("entry", "a", .fallthrough),
            Fixture.edge("a", "join", .fallthrough),
            Fixture.edge("join", "exit", .fallthrough)
        ]
        old.names.removeAll { $0 == "r" }
        let delta = FlowPathDelta(function: Fixture.function(old: old, new: old, modified: ["a"]))

        let change = try XCTUnwrap(delta.paths.first)
        XCTAssertEqual(change.terminal.lastStatementID, Fixture.deltaID("a"))
    }

    func testUnchangedFunctionHasNoPathChanges() {
        let delta = FlowPathDelta(function: Fixture.function(old: Self.guarded, new: Self.guarded, affected: ["a"]))

        XCTAssertEqual(delta.paths, [], "Affected nodes are not changes")
        XCTAssertEqual(delta.pathCounts, FlowPathCounts(old: 2, new: 2))
        XCTAssertFalse(delta.truncated)
        XCTAssertEqual(delta.diagnostics, [])
    }

    func testAddedAndRemovedFunctionsListEveryPath() {
        let added = FlowPathDelta(function: Fixture.function(old: nil, new: Self.guarded))
        XCTAssertEqual(added.paths.map(\.kind), [.added, .added])
        XCTAssertEqual(added.pathCounts, FlowPathCounts(old: nil, new: 2))

        let removed = FlowPathDelta(function: Fixture.function(old: Self.guarded, new: nil))
        XCTAssertEqual(removed.paths.map(\.kind), [.removed, .removed])
        XCTAssertEqual(removed.pathCounts, FlowPathCounts(old: 2, new: nil))
    }

    func testFunctionWithoutGraphsSaysSo() {
        let delta = FlowPathDelta(function: Fixture.function(old: nil, new: nil))

        XCTAssertEqual(delta.paths, [])
        XCTAssertEqual(delta.pathCounts, FlowPathCounts(old: nil, new: nil))
        XCTAssertEqual(delta.diagnostics.map(\.code), [.missingGraph])
    }

    func testFormattingOnlyChangeHasNoPathChangesAfterNoiseFiltering() {
        let function = Fixture.function(
            old: Self.guarded,
            new: Self.guarded,
            modified: ["a"],
            noise: ["a": .formatting]
        )
        XCTAssertEqual(
            FlowPathDelta(function: function).paths.map(\.kind),
            [.modified],
            "Unfiltered, the formatting change counts on the one path through it"
        )

        let filtered = FlowNoiseFilter.apply(.hideFormatting, to: function).function

        XCTAssertEqual(FlowPathDelta(function: filtered).paths, [])
    }

    func testAHiddenCaseLabelDoesNotChangeItsPaths() {
        func graph(_ label: String, target: String = "a") -> Fixture.Graph {
            Fixture.Graph(
                names: ["entry", "s", "a", "b", "exit", "error"],
                edges: [
                    Fixture.edge("entry", "s", .fallthrough),
                    Fixture.edge("s", target, .switchCase, label),
                    Fixture.edge("s", "b", .switchCase, "default"),
                    Fixture.edge("a", "exit", .fallthrough),
                    Fixture.edge("b", "exit", .fallthrough)
                ],
                labels: [target: label]
            )
        }
        let original = graph("case 1, 2")
        let commented = graph("case 1, /* pair */ 2")
        let function = Fixture.function(old: original, new: commented, modified: ["a"], noise: ["a": .formatting])
        XCTAssertEqual(FlowPathDelta(function: function).paths.map(\.kind), [.modified])
        XCTAssertTrue(FlowPathDelta(function: FlowNoiseFilter.apply(.hideFormatting, to: function).function)
            .paths.isEmpty)

        let redirected = Fixture.function(
            old: original,
            new: graph("case 1, /* pair */ 2", target: "b"),
            modified: ["a"],
            noise: ["a": .formatting]
        )
        XCTAssertFalse(FlowPathDelta(function: FlowNoiseFilter.apply(.hideFormatting, to: redirected).function)
            .paths.isEmpty)
    }

    func testEachSideKeepsItsActualEdgesWhenStatementsSwap() throws {
        func graph(_ first: String, _ second: String) -> Fixture.Graph {
            Fixture.Graph(
                names: ["entry", first, second, "exit", "error"],
                edges: [
                    Fixture.edge("entry", first, .fallthrough),
                    Fixture.edge(first, second, .fallthrough),
                    Fixture.edge(second, "exit", .fallthrough)
                ]
            )
        }
        let function = Fixture.function(old: graph("a", "b"), new: graph("b", "a"))
        let change = try XCTUnwrap(FlowPathDelta(function: function).paths.first)
        func edges(_ route: [StableID]?, _ edge: KeyPath<FlowEdgeDelta, FlowEdge?>) throws -> [String] {
            try XCTUnwrap(route).map { id in
                let side = try XCTUnwrap(function.edges.first { $0.id == id }?[keyPath: edge])
                return "\(side.source.rawValue) → \(side.target.rawValue)"
            }
        }
        XCTAssertEqual(try edges(change.oldEdgeIDs, \.old), ["old.entry → old.a", "old.a → old.b", "old.b → old.exit"])
        XCTAssertEqual(try edges(change.newEdgeIDs, \.new), ["new.entry → new.b", "new.b → new.a", "new.a → new.exit"])
    }

    func testParallelBranchesWithTheSameEndpointsKeepSeparateEdgeIDs() throws {
        let graph = Fixture.Graph(
            names: ["entry", "c", "exit", "error"],
            edges: [
                Fixture.edge("entry", "c", .fallthrough),
                Fixture.edge("c", "exit", .conditionTrue),
                Fixture.edge("c", "exit", .conditionFalse)
            ]
        )
        let delta = FlowPathDelta(function: Fixture.function(old: graph, new: graph, modified: ["c"]))
        XCTAssertEqual(delta.paths.count, 2)
        let edges = try delta.paths.map { try XCTUnwrap($0.newEdgeIDs) }
        XCTAssertEqual(edges.map(\.count), [2, 2])
        XCTAssertEqual(edges[0].first, edges[1].first)
        XCTAssertNotEqual(edges[0].last, edges[1].last)
    }
}
