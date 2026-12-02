import FlowDeltaAnalysis
import FlowDeltaCore
import Foundation
import XCTest

/// Pins the node-pairing ladder on the shapes that break naive projection: copies that share a root, links that
/// can never pair, owners without a header of their own, malformed graphs and large groups of copies.
final class NodePairingRobustnessTests: XCTestCase {
    private typealias Fixture = PairingFixture

    /// Swift lowers a `defer` into one copy per exit, each rooted at the `defer` statement. A new early return
    /// moves every later node, so no copy keeps its ID; each copy pairs with the copy whose exit its own exit
    /// paired with, not with the nearest copy.
    func testCopiesSharingARootPairThroughTheirExits() throws {
        func copy(_ name: String, order: Int) -> FlowNode {
            let root = name.hasSuffix("'") ? "defer'" : "defer"
            return Fixture.node(name, .deferBlock, label: "defer { log() }", order: order, syntax: [root])
        }
        func exit(_ name: String, label: String, order: Int) -> [FlowNode] {
            [Fixture.node(name, label: label, order: order, syntax: [name]), copy("copy-\(name)", order: order + 1)]
        }
        func edges(_ names: [String]) -> [FlowEdge] {
            names.flatMap { name in
                [
                    Fixture.edge(name, "copy-\(name)", .deferredFlow, "return"),
                    Fixture.edge("copy-\(name)", "exit", .returnFlow, "return")
                ]
            }
        }
        var fixture = Fixture()
        fixture.old.nodes = [Fixture.node("if-a", .condition, label: "if a", order: 0, syntax: ["cond-a"])]
            + exit("ret1", label: "return 1", order: 1) + exit("ret2", label: "return 2", order: 3)
        fixture.old.edges = edges(["ret1", "ret2"])
        fixture.new.nodes = [Fixture.node("if-b'", .condition, label: "if b", order: 0, syntax: ["cond-b'"])]
            + exit("ret0'", label: "return 0", order: 1)
            + [Fixture.node("if-a'", .condition, label: "if a", order: 3, syntax: ["cond-a'"])]
            + exit("ret1'", label: "return 1", order: 4) + exit("ret2'", label: "return 2", order: 6)
        fixture.new.edges = edges(["ret0'", "ret1'", "ret2'"])
        fixture.mappings = ["defer", "cond-a", "ret1", "ret2"].map { ($0, $0 + "'") }

        XCTAssertEqual(try Fixture.statementSummary(fixture.build()), [
            "copy-ret1→copy-ret1' retained",
            "copy-ret2→copy-ret2' retained",
            "if-a→if-a' retained",
            "ret1→ret1' retained",
            "ret2→ret2' retained",
            "–→copy-ret0' added",
            "–→if-b' added",
            "–→ret0' added"
        ])
    }

    /// `defer { cleanup() }; try work()` copies the `defer` body twice after `try work()`: once for its throw and
    /// once for the function's normal end. The copies share their role, owner and predecessor and differ only by
    /// their `.deferredFlow` edge's label, so they pair by that label: the error path with the error path, even when
    /// a statement added before `try work()` changes every ID and the new graph lists the copies the other way round.
    func testCopiesAfterOneStatementPairByTheirExitLabel() throws {
        func copy(_ name: String, order: Int, owner: String) -> FlowNode {
            Fixture.node(
                name,
                .deferBlock,
                label: "defer { cleanup() }",
                order: order,
                syntax: [owner],
                synthesis: (role: FlowNodeSynthesis.deferCopy, owner: owner)
            )
        }
        func edges(_ suffix: String, first: String) -> [FlowEdge] {
            [
                Fixture.edge(first, "work\(suffix)", .fallthrough),
                Fixture.edge("work\(suffix)", "throwing\(suffix)", .deferredFlow, "throwing-expression"),
                Fixture.edge("work\(suffix)", "normal\(suffix)", .deferredFlow, "normal-exit"),
                Fixture.edge("throwing\(suffix)", "error-exit", .throwFlow, "throws"),
                Fixture.edge("normal\(suffix)", "exit", .fallthrough)
            ]
        }
        var fixture = Fixture()
        fixture.old.nodes = [
            Fixture.node("register", .deferBlock, label: "register defer { cleanup() }", order: 0, syntax: ["defer"]),
            Fixture.node("work", label: "try work()", order: 1, syntax: ["work"]),
            copy("throwing", order: 2, owner: "defer"),
            copy("normal", order: 3, owner: "defer")
        ]
        fixture.old.edges = [Fixture.edge("register", "work", .fallthrough)] + edges("", first: "register")
        fixture.new.nodes = [
            Fixture.node("register'", .deferBlock, label: "register defer { cleanup() }", order: 0, syntax: ["defer'"]),
            Fixture.node("prepare'", label: "prepare()", order: 1, syntax: ["prepare'"]),
            Fixture.node("work'", label: "try work()", order: 2, syntax: ["work'"]),
            copy("normal'", order: 3, owner: "defer'"),
            copy("throwing'", order: 4, owner: "defer'")
        ]
        fixture.new.edges = [Fixture.edge("register'", "prepare'", .fallthrough)] + edges("'", first: "prepare'")
        fixture.mappings = [("defer", "defer'"), ("work", "work'")]

        let delta = try fixture.build()

        XCTAssertEqual(Fixture.statementSummary(delta), [
            "normal→normal' retained",
            "register→register' retained",
            "throwing→throwing' retained",
            "work→work' retained",
            "–→prepare' added"
        ])
        XCTAssertEqual(Fixture.edgeSummary(delta).filter { $0.contains("throwing") }, [
            "control throwing→error-exit throws ⇒ throwing'→error-exit throws retained",
            "control work→throwing throwing-expression ⇒ work'→throwing' throwing-expression retained"
        ])
    }

    /// Copies that keep their IDs pair by ID, wherever a new copy appears among them.
    func testCopiesSharingARootPairByIDFirst() throws {
        var fixture = Fixture()
        fixture.old.nodes = ["x", "y"].enumerated().map { order, name in
            Fixture.node(name, .deferBlock, label: "defer { log() }", order: order, syntax: ["defer"])
        }
        fixture.new.nodes = ["z", "x", "y"].enumerated().map { order, name in
            Fixture.node(name, .deferBlock, label: "defer { log() }", order: order, syntax: ["defer'"])
        }
        fixture.mappings = [("defer", "defer'")]

        XCTAssertEqual(try Fixture.statementSummary(fixture.build()), [
            "x→x retained",
            "y→y retained",
            "–→z added"
        ])
    }

    /// P's syntax maps into a condition, which a statement can never pair with; P still pairs with its ID twin.
    func testIDEqualityIgnoresLinksThatCouldNeverPair() throws {
        var fixture = Fixture()
        fixture.old.nodes = [Fixture.node("p", label: "work()", order: 0, syntax: ["s1"])]
        fixture.new.nodes = [
            Fixture.node("p", label: "rework()", order: 0, syntax: ["t9"]),
            Fixture.node("r", .condition, label: "if work()", order: 1, syntax: ["t1"])
        ]
        fixture.mappings = [("s1", "t1")]

        XCTAssertEqual(try Fixture.statementSummary(fixture.build()), [
            "p→p modified",
            "–→r added"
        ])
    }

    /// An `if a` moves from one `do` block into another. Neither `do` has a header of its own, so the nested
    /// condition must not stand in for one and carry the blocks' joins across: not by lying below the `do`, and
    /// not by being the node a recorded `do` region is entered through, since the `if`'s smaller region is too.
    func testOwnersWithoutAHeaderDoNotBorrowANestedOne() throws {
        func join(_ name: String, order: Int, owner: String) -> FlowNode {
            Fixture.node(name, label: "after do", order: order, synthesis: (role: "do-exit", owner: owner))
        }
        func block(_ name: String, _ statement: SyntaxNode) -> SyntaxNode {
            Fixture.syntax(name, [Fixture.syntax("statements-\(name)", [statement])])
        }
        func regions(_ suffix: String, ifIn doWithIf: String, workIn doWithWork: String) -> [FlowRegion] {
            [
                Fixture.region(.do, owner: doWithIf, entry: "cond-a\(suffix)", nodes: [
                    "cond-a\(suffix)", "join\(doWithIf.dropFirst(2))"
                ]),
                Fixture.region(.if, owner: "if-a\(suffix)", entry: "cond-a\(suffix)", nodes: ["cond-a\(suffix)"]),
                Fixture.region(.do, owner: doWithWork, entry: "work\(suffix)", nodes: [
                    "work\(suffix)", "join\(doWithWork.dropFirst(2))"
                ])
            ]
        }
        let ifA = Fixture.syntax("if-a", [Fixture.syntax("cond-a")])
        let ifA2 = Fixture.syntax("if-a'", [Fixture.syntax("cond-a'")])
        var fixture = Fixture()
        fixture.old.nodes = [
            Fixture.node("cond-a", .condition, label: "if a", order: 0, syntax: ["cond-a"]),
            join("join1", order: 1, owner: "do1"),
            Fixture.node("work", label: "work()", order: 2, syntax: ["work"]),
            join("join2", order: 3, owner: "do2")
        ]
        fixture.old.body = Fixture.syntax("body", [block("do1", ifA), block("do2", Fixture.syntax("work"))])
        fixture.new.nodes = [
            Fixture.node("work'", label: "work()", order: 0, syntax: ["work'"]),
            join("join1'", order: 1, owner: "do1'"),
            Fixture.node("cond-a'", .condition, label: "if a", order: 2, syntax: ["cond-a'"]),
            join("join2'", order: 3, owner: "do2'")
        ]
        fixture.new.body = Fixture.syntax("body'", [block("do1'", Fixture.syntax("work'")), block("do2'", ifA2)])
        fixture.mappings = [("body", "body'"), ("if-a", "if-a'"), ("cond-a", "cond-a'"), ("work", "work'")]
        let expected = [
            "cond-a→cond-a' retained",
            "join1→– removed",
            "join2→– removed",
            "work→work' retained",
            "–→join1' added",
            "–→join2' added"
        ]

        XCTAssertEqual(try Fixture.statementSummary(fixture.build()), expected)
        fixture.old.regions = regions("", ifIn: "do1", workIn: "do2")
        fixture.new.regions = regions("'", ifIn: "do2'", workIn: "do1'")
        XCTAssertEqual(try Fixture.statementSummary(fixture.build()), expected)
    }

    /// A recorded region names its owner's header however deep the header's syntax lies; without the region, a
    /// header that deep is too far below the loop to count.
    func testRegionEntryIsTheOwnersHeader() throws {
        var fixture = Fixture()
        for (side, suffix) in [(\Fixture.old, ""), (\Fixture.new, "'")] {
            fixture[keyPath: side].nodes = [
                Fixture.node("head\(suffix)", .condition, label: "while ready", order: 0, syntax: ["cond\(suffix)"]),
                Fixture.node(
                    "join\(suffix)",
                    label: "after while",
                    order: 1,
                    synthesis: (role: "loop-exit", owner: "loop\(suffix)")
                )
            ]
            fixture[keyPath: side].body = Fixture.syntax("body\(suffix)", [
                Fixture.syntax("loop\(suffix)", [
                    Fixture.syntax(
                        "wrap\(suffix)",
                        [Fixture.syntax("deeper\(suffix)", [Fixture.syntax("cond\(suffix)")])]
                    )
                ])
            ])
        }
        fixture.mappings = [("cond", "cond'")]

        XCTAssertEqual(try Fixture.statementSummary(fixture.build()), [
            "head→head' retained",
            "join→– removed",
            "–→join' added"
        ])
        for (side, suffix) in [(\Fixture.old, ""), (\Fixture.new, "'")] {
            fixture[keyPath: side].regions = [
                Fixture.region(
                    .loop,
                    owner: "loop\(suffix)",
                    entry: "head\(suffix)",
                    nodes: ["head\(suffix)", "join\(suffix)"]
                )
            ]
        }
        XCTAssertEqual(try Fixture.statementSummary(fixture.build()), [
            "head→head' retained",
            "join→join' retained"
        ])
    }

    /// The header fallback never contradicts what the mapping says about the owners themselves: O maps to N1 while
    /// its header paired into N2, and N2 is mapped from P2 while P's header paired into it.
    func testHeaderFallbackRespectsOwnerMappings() throws {
        func header(_ name: String, order: Int) -> FlowNode {
            Fixture.node(name, .condition, label: "while \(name.prefix(1))", order: order, syntax: ["cond-\(name)"])
        }
        func join(_ name: String, order: Int, owner: String) -> FlowNode {
            Fixture.node(name, label: "after while", order: order, synthesis: (role: "loop-exit", owner: owner))
        }
        func owner(_ name: String, header: String?) -> SyntaxNode {
            Fixture.syntax(name, header.map { [Fixture.syntax("cond-\($0)")] } ?? [])
        }
        var fixture = Fixture()
        fixture.old.nodes = [
            header("o", order: 0),
            join("join-o", order: 1, owner: "O"),
            header("p", order: 2),
            join("join-p", order: 3, owner: "P")
        ]
        fixture.old.body = Fixture.syntax("body", [
            owner("O", header: "o"), owner("P", header: "p"), owner("P2", header: nil)
        ])
        fixture.new.nodes = [
            header("o'", order: 0),
            join("join-n2", order: 1, owner: "N2"),
            header("p'", order: 2),
            join("join-m2", order: 3, owner: "M2")
        ]
        fixture.new.body = Fixture.syntax("body'", [
            owner("N1", header: nil), owner("N2", header: "o'"), owner("M2", header: "p'")
        ])
        fixture.mappings = [("O", "N1"), ("P2", "M2"), ("cond-o", "cond-o'"), ("cond-p", "cond-p'")]

        XCTAssertEqual(try Fixture.statementSummary(fixture.build()), [
            "join-o→– removed",
            "join-p→– removed",
            "o→o' retained",
            "p→p' retained",
            "–→join-m2 added",
            "–→join-n2 added"
        ])
    }

    /// Projection treats copies that share a root as one class, so 150 copies of a 40-node `defer` body on each
    /// side cost one link per mapped syntax node, not one per pair of copies.
    func testCopiesSharingARootStayFast() throws {
        let count = 150
        var fixture = Fixture()
        for (side, suffix) in [(\Fixture.old, ""), (\Fixture.new, "'")] {
            fixture[keyPath: side].nodes = (0 ..< count).map { index in
                Fixture.node("copy\(index)", .deferBlock, label: "defer", order: index, syntax: ["defer\(suffix)"])
            }
            fixture[keyPath: side].body = Fixture.syntax("body\(suffix)", [
                Fixture.syntax("defer\(suffix)", (1 ..< 40).map { Fixture.syntax("part\($0)\(suffix)") })
            ])
        }
        fixture.mappings = [("body", "body'"), ("defer", "defer'")] + (1 ..< 40).map { ("part\($0)", "part\($0)'") }

        let start = Date()
        let delta = try fixture.build()
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(delta.nodes.count { $0.state == .retained }, count + 3)
        XCTAssertLessThan(elapsed, 0.5)
    }

    /// A graph decoded from a report can repeat a node ID. Only the first node with an ID pairs, so pairs stay
    /// one-to-one by ID, and only the first appears in the delta, paired or not.
    func testRepeatedNodeIDsPairOnlyOnce() throws {
        var fixture = Fixture()
        fixture.decodesGraphs = true
        for (side, suffix) in [(\Fixture.old, ""), (\Fixture.new, "'")] {
            fixture[keyPath: side].nodes = [
                Fixture.node("a", label: "first()", order: 0, syntax: ["first\(suffix)"]),
                Fixture.node("a", label: "second()", order: 1, syntax: ["second\(suffix)"]),
                Fixture.node("b", label: "last()", order: 2, syntax: ["last\(suffix)"])
            ]
            fixture[keyPath: side].edges = [Fixture.edge("a", "b", .fallthrough)]
            fixture[keyPath: side].dataEdges = [Fixture.dataEdge("value", "a", "b")]
        }
        fixture.old.nodes += [
            Fixture.node("z", label: "gone()", order: 3, syntax: ["gone"]),
            Fixture.node("z", label: "gone again()", order: 4, syntax: ["gone-again"])
        ]
        fixture.mappings = [("first", "first'"), ("second", "second'"), ("last", "last'")]

        let delta = try fixture.build()

        XCTAssertEqual(Fixture.statementSummary(delta), ["a→a retained", "b→b retained", "z→– removed"])
        XCTAssertEqual(Fixture.edgeSummary(delta), [
            "control a→b nil ⇒ a→b nil retained",
            "data a→b value ⇒ a→b value retained"
        ])
    }

    /// Among equally strong links, the pair closer in source order wins, then the pair with the lower IDs, however
    /// many other nodes sit between them.
    func testProjectionTiesPreferCloserSourceOrderThenLowerIDs() throws {
        var fixture = Fixture()
        fixture.old.nodes = [
            Fixture.node("c", label: "c()", order: 10, syntax: ["c1", "c2"]),
            Fixture.node("d", label: "d()", order: 20, syntax: ["d1", "d2"])
        ]
        fixture.new.nodes = [
            Fixture.node("p", label: "p()", order: 2, syntax: ["p1"]),
            Fixture.node("q", label: "q()", order: 11, syntax: ["q1"]),
            Fixture.node("x", label: "x()", order: 19, syntax: ["x1"]),
            Fixture.node("w", label: "w()", order: 21, syntax: ["w1"])
        ]
        fixture.mappings = [("c1", "p1"), ("c2", "q1"), ("d1", "x1"), ("d2", "w1")]

        XCTAssertEqual(try Fixture.statementSummary(fixture.build()), [
            "c→q modified",
            "d→w modified",
            "–→p added",
            "–→x added"
        ])
    }

    /// Parenthesizing a switch subject changes only the decision's header: Swift's `switch x` → `switch (x)` wraps
    /// the subject in a tuple that GumTree maps nothing into, yet the switch statement maps, so its decision pairs
    /// with the new one, and every case still pairs.
    func testParenthesizedSwitchSubjectKeepsTheDecisionPaired() throws {
        let fixtures: [(path: String, language: SourceLanguage, old: String, new: String)] = [
            (
                "run.swift",
                .swift,
                "func run(x: Int) -> Int {\n    switch x {\n    case 1: return 4\n    default: return 0\n    }\n}\n",
                "func run(x: Int) -> Int {\n    switch (x) {\n    case 1: return 4\n    default: return 0\n    }\n}\n"
            ),
            (
                "run.js",
                .javascript,
                "function run(x) { switch (x) { case 1: return 4; default: return 0; } }",
                "function run(x) { switch ((x)) { case 1: return 4; default: return 0; } }"
            ),
            (
                "run.ts",
                .typescript,
                "function run(x: number) { switch (x) { case 1: return 4; default: return 0; } }",
                "function run(x: number) { switch ((x)) { case 1: return 4; default: return 0; } }"
            )
        ]
        for fixture in fixtures {
            func snapshot(_ revision: RevisionIdentity, _ text: String) -> SourceSnapshot {
                SourceSnapshot(path: fixture.path, revision: revision, language: fixture.language, text: text)
            }
            let base = RevisionIdentity("base")
            let target = RevisionIdentity("target")
            let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [
                FileComparison(old: snapshot(base, fixture.old), new: snapshot(target, fixture.new))
            ]))
            let nodes = try XCTUnwrap(report.functionDeltas.first, fixture.path).nodes
            XCTAssertEqual(nodes.filter { $0.old == nil || $0.new == nil }.map(\.state), [], fixture.path)
            let decision = try XCTUnwrap(nodes.first { $0.new?.kind == .condition }, fixture.path)
            XCTAssertNotNil(decision.old, fixture.path)
            if fixture.language == .swift {
                XCTAssertTrue(decision.state == .retained || decision.noise != nil, "\(decision.state)")
            }
            let cases = nodes.filter { $0.new?.kind == .switchCase || $0.old?.kind == .switchCase }
            XCTAssertEqual(cases.count, 2, fixture.path)
            XCTAssertTrue(cases.allSatisfy { $0.old?.label == $0.new?.label }, fixture.path)
        }
    }
}
