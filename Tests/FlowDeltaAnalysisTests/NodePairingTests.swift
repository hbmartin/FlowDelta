import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Pins how `MatchedFlowDeltaBuilder` pairs old and new flow nodes and edges, on hand-built graphs whose IDs are
/// readable names. The path has no language, so pairs compare by label and no statement-reorder evidence applies.
final class NodePairingTests: XCTestCase {
    func testEdgePairingIsIndependentOfDictionaryOrder() throws {
        var generator = SplitMix64(seed: 0xED6E_5EED)
        var summaries: Set<[String]> = []
        // Each build hashes fresh dictionaries of a different size, holding the edges in a different order.
        for padding in 0 ..< 32 {
            let fixture = PairingFixture.ambiguousEdges(padding: padding % 8, generator: &generator)
            let delta = try fixture.build()
            let summary = PairingFixture.edgeSummary(delta).filter { !$0.contains("pad") }
            summaries.insert(summary)
            XCTAssertEqual(summary, [
                "control a→b a ⇒ a→b b modified",
                "control – ⇒ a→b c added",
                "control – ⇒ a→b d added",
                "data a→b node ⇒ a→b node retained",
                "data a→b rules ⇒ a→b isMemberTerminator modified",
                "data – ⇒ a→b options added"
            ])
        }
        XCTAssertEqual(summaries.count, 1)
    }

    /// Two loops keep their headers and bodies while a statement before them is removed, which moves every syntax
    /// and flow ID after it. Their joins share a label, so only their roles and owners can pair them.
    func testUnchangedLoopJoinsAreRetainedWhenAStatementInsideChanges() throws {
        typealias Fixture = PairingFixture
        var fixture = Fixture()
        func loop(_ suffix: String, _ index: Int, order: Int, body: String) -> [FlowNode] {
            [
                Fixture.node(
                    "for\(index)\(suffix)",
                    .condition,
                    label: "for item in items\(index)",
                    order: order,
                    syntax: ["for\(index)-head\(suffix)"]
                ),
                Fixture.node("body\(index)\(suffix)", label: body, order: order + 1, syntax: ["body\(index)\(suffix)"]),
                Fixture.node(
                    "after\(index)\(suffix)",
                    label: "after for",
                    order: order + 2,
                    synthesis: (role: "loop-exit", owner: "for\(index)\(suffix)")
                )
            ]
        }
        func loopEdges(_ suffix: String, _ index: Int, from previous: String) -> [FlowEdge] {
            let (head, body, after) = ("for\(index)\(suffix)", "body\(index)\(suffix)", "after\(index)\(suffix)")
            return [
                Fixture.edge(previous, head, .fallthrough),
                Fixture.edge(head, body, .conditionTrue, "next"),
                Fixture.edge(body, head, .loopBack, "repeat"),
                Fixture.edge(head, after, .conditionFalse, "done")
            ]
        }
        func loopSyntax(_ suffix: String, _ index: Int) -> SyntaxNode {
            Fixture.syntax("for\(index)\(suffix)", [
                Fixture.syntax("for\(index)-head\(suffix)"),
                Fixture.syntax("body\(index)\(suffix)")
            ])
        }
        fixture.old.nodes = [Fixture.node("label", label: "let label = branch.label", order: 0, syntax: ["label"])]
            + loop("", 1, order: 1, body: "use(label)") + loop("", 2, order: 4, body: "work()")
        fixture.old.edges = [Fixture.edge("entry", "label", .fallthrough)] + loopEdges("", 1, from: "label")
            + loopEdges("", 2, from: "after1") + [Fixture.edge("after2", "exit", .fallthrough)]
        fixture.old.body = Fixture.syntax("body", [Fixture.syntax("label"), loopSyntax("", 1), loopSyntax("", 2)])
        fixture.new.nodes = loop("'", 1, order: 1, body: "use(branch.label)") + loop("'", 2, order: 4, body: "work()")
        fixture.new.edges = loopEdges("'", 1, from: "entry") + loopEdges("'", 2, from: "after1'")
            + [Fixture.edge("after2'", "exit", .fallthrough)]
        fixture.new.body = Fixture.syntax("body'", [loopSyntax("'", 1), loopSyntax("'", 2)])
        fixture.mappings = ["body", "for1", "for1-head", "body1", "for2", "for2-head", "body2"].map { ($0, $0 + "'") }

        let delta = try fixture.build()

        XCTAssertEqual(Fixture.nodeSummary(delta), [
            "after1→after1' retained",
            "after2→after2' retained",
            "body1→body1' modified",
            "body2→body2' retained",
            "entry→entry retained",
            "error-exit→error-exit retained",
            "exit→exit retained",
            "for1→for1' retained",
            "for2→for2' retained",
            "label→– removed"
        ])
        XCTAssertEqual(Fixture.edgeSummary(delta).filter { !$0.hasSuffix("retained") }, [
            "control entry→label nil ⇒ – removed",
            "control label→for1 nil ⇒ – removed",
            "control – ⇒ entry→for1' nil added"
        ])
        XCTAssertFalse(delta.classifications.contains(.loopChanged))
    }

    func testStructuralNodesPairByRoleAndOwner() throws {
        typealias Fixture = PairingFixture
        var fixture = Fixture()
        func join(_ name: String, label: String = "after for", order: Int, role: String = "loop-exit", owner: String)
            -> FlowNode
        {
            Fixture.node(name, label: label, order: order, synthesis: (role: role, owner: owner))
        }
        fixture.old.nodes = [
            // Owners that map crosswise: each join follows its owner, not its position.
            join("a", order: 0, owner: "loopA"),
            join("b", order: 1, owner: "loopB"),
            // Owners that map, but the roles differ.
            join("c", label: "after", order: 2, owner: "loopC"),
            // An owner that does not map, whose header node pairs.
            Fixture.node("head-d", .condition, label: "while ready", order: 3, syntax: ["cond-d"]),
            join("d", label: "after while", order: 4, owner: "loopD"),
            // An owner that does not map, without a header node; the label alone does not pair it.
            join("e", label: "after repeat", order: 5, owner: "loopE")
        ]
        fixture.new.nodes = [
            join("a'", order: 0, owner: "loopA'"),
            join("b'", order: 1, owner: "loopB'"),
            join("c'", label: "after", order: 2, role: "switch-exit", owner: "loopC'"),
            Fixture.node("head-d'", .condition, label: "while isReady", order: 3, syntax: ["cond-d'"]),
            join("d'", label: "after while", order: 4, owner: "loopD'"),
            join("e'", label: "after repeat", order: 5, owner: "loopE'")
        ]
        fixture.old.body = Fixture.syntax("body", [
            Fixture.syntax("loopD", [Fixture.syntax("cond-d", [Fixture.syntax("ready")])])
        ])
        fixture.new.body = Fixture.syntax("body'", [
            Fixture.syntax("loopD'", [Fixture.syntax("cond-d'", [Fixture.syntax("isReady")])])
        ])
        fixture.mappings = [("loopA", "loopB'"), ("loopB", "loopA'"), ("loopC", "loopC'"), ("cond-d", "cond-d'")]

        XCTAssertEqual(try Fixture.statementSummary(fixture.build()), [
            "a→b' retained",
            "b→a' retained",
            "c→– removed",
            "d→d' retained",
            "e→– removed",
            "head-d→head-d' modified",
            "–→c' added",
            "–→e' added"
        ])
    }

    /// Old A shares three mapped syntax nodes with X and two with Y; old B shares two with X only. Taking the
    /// heaviest link first would leave B unpaired; assignment pairs both, sharing four nodes instead of three.
    func testAmbiguousProjectionUsesAssignment() throws {
        typealias Fixture = PairingFixture
        var fixture = Fixture()
        fixture.old.nodes = [
            Fixture.node("a", label: "a()", order: 0, syntax: ["a1", "a2", "a3", "a4", "a5"]),
            Fixture.node("b", label: "b()", order: 1, syntax: ["b1", "b2"]),
            Fixture.node("c", label: "c()", order: 2, syntax: ["c1", "c2"])
        ]
        fixture.new.nodes = [
            Fixture.node("x", label: "x()", order: 0, syntax: ["x1", "x2", "x3", "x4", "x5"]),
            Fixture.node("y", label: "y()", order: 1, syntax: ["y1", "y2"]),
            // C links to P and Q equally; the tie goes to the closer node in source order.
            Fixture.node("p", label: "p()", order: 2, syntax: ["p1"]),
            Fixture.node("q", label: "q()", order: 3, syntax: ["q1"])
        ]
        fixture.mappings = [
            ("a1", "x1"), ("a2", "x2"), ("a3", "x3"), ("a4", "y1"), ("a5", "y2"), ("b1", "x4"), ("b2", "x5"),
            ("c1", "q1"), ("c2", "p1")
        ]

        let delta = try fixture.build()

        XCTAssertEqual(Fixture.statementSummary(delta), [
            "a→y modified",
            "b→x modified",
            "c→p modified",
            "–→q added"
        ])
        let confidence = delta.nodes.first { $0.old?.id == Fixture.flowID("a") }?.confidence
        XCTAssertEqual(confidence, MatchConfidence(tier: .gumTree, score: 1))
    }

    func testIDEqualityYieldsToSyntaxMapping() throws {
        typealias Fixture = PairingFixture
        var fixture = Fixture()
        fixture.old.nodes = [
            // P's syntax maps to R although Q has P's ID.
            Fixture.node("p", label: "work()", order: 0, syntax: ["s1"]),
            // S's syntax maps to T, which pairs with the heavier U; V has S's ID but is not paired with it.
            Fixture.node("u", label: "update(a, b)", order: 1, syntax: ["u1", "u2"]),
            Fixture.node("s", label: "drop()", order: 2, syntax: ["s3"]),
            // W's syntax maps nowhere and nothing maps to its ID twin, so equal IDs pair them.
            Fixture.node("w", label: "wait()", order: 3, syntax: ["w1"])
        ]
        fixture.new.nodes = [
            Fixture.node("p", label: "other()", order: 0, syntax: ["t9"]),
            Fixture.node("r", label: "work()", order: 1, syntax: ["t1"]),
            Fixture.node("t", label: "update(a, b, c)", order: 2, syntax: ["v1", "v2", "v3"]),
            Fixture.node("s", label: "fresh()", order: 3, syntax: ["v9"]),
            Fixture.node("w", label: "waitAll()", order: 4, syntax: ["w1'"])
        ]
        fixture.mappings = [("s1", "t1"), ("u1", "v1"), ("u2", "v2"), ("s3", "v3")]

        XCTAssertEqual(try Fixture.statementSummary(fixture.build()), [
            "p→r retained",
            "s→– removed",
            "u→t modified",
            "w→w modified",
            "–→p added",
            "–→s added"
        ])
    }

    /// A Python condition loses its redundant parentheses: the old root is the parenthesized expression, whose
    /// comparison maps to the new root.
    func testProjectionCountsSyntaxBelowAHeaderRoot() throws {
        typealias Fixture = PairingFixture
        var fixture = Fixture()
        fixture.old.nodes = [Fixture.node("if", .condition, label: "if (value < low)", order: 0, syntax: ["paren"])]
        fixture.new.nodes = [Fixture.node("if'", .condition, label: "if value < low", order: 0, syntax: ["compare'"])]
        fixture.old.body = Fixture.syntax("body", [
            Fixture.syntax("paren", [
                Fixture.syntax("("),
                Fixture.syntax("compare", ["value", "<", "low"].map { Fixture.syntax($0) }),
                Fixture.syntax(")")
            ])
        ])
        fixture.new.body = Fixture.syntax("body'", [
            Fixture.syntax("compare'", ["value'", "<'", "low'"].map { Fixture.syntax($0) })
        ])
        fixture.mappings = [("body", "body'")] + ["compare", "value", "<", "low"].map { ($0, $0 + "'") }

        XCTAssertTrue(try Fixture.nodeSummary(fixture.build()).contains("if→if' modified"))
    }

    /// A local is inlined into the return: the old declaration shares its whole initializer with the new return,
    /// but the return statements themselves map, and that root link wins.
    func testRootLinksOutweighSharedDescendants() throws {
        typealias Fixture = PairingFixture
        var fixture = Fixture()
        fixture.old.nodes = [
            Fixture.node("declare", label: "discount := price * rate", order: 0, syntax: ["declare"]),
            Fixture.node("return", label: "return price - discount", order: 1, syntax: ["return"])
        ]
        fixture.new.nodes = [Fixture.node("return'", label: "return price - price*rate", order: 0, syntax: ["return'"])]
        func product(_ suffix: String) -> SyntaxNode {
            Fixture.syntax("product\(suffix)", ["price", "*", "rate"].map { Fixture.syntax($0 + suffix) })
        }
        fixture.old.body = Fixture.syntax("body", [
            Fixture.syntax("declare", [Fixture.syntax("discount"), product("")]),
            Fixture.syntax("return", [Fixture.syntax("difference", [Fixture.syntax("discount-use")])])
        ])
        fixture.new.body = Fixture.syntax("body'", [
            Fixture.syntax("return'", [Fixture.syntax("difference'", [product("'")])])
        ])
        fixture.mappings = ["body", "return", "product", "price", "*", "rate"].map { ($0, $0 + "'") }

        XCTAssertEqual(try Fixture.statementSummary(fixture.build()), [
            "declare→– removed",
            "return→return' modified"
        ])
    }

    /// Without a mapping between their roots, statements pair only when their mapped syntax makes up half their
    /// syntax and includes a named leaf: a recovered `try` keyword or one shared argument is not enough.
    func testWeakDescendantLinksDoNotPairStatements() throws {
        typealias Fixture = PairingFixture
        func statement(_ name: String, try tryName: String, identifiers: [String]) -> SyntaxNode {
            Fixture.syntax(
                name,
                [Fixture.syntax(tryName, [Fixture.syntax("try-\(tryName)", named: false)])]
                    + identifiers.map { Fixture.syntax($0) }
            )
        }
        var fixture = Fixture()
        fixture.old.nodes = ["detach", "report", "store"].enumerated().map { order, name in
            Fixture.node(name, order: order, syntax: [name])
        }
        fixture.new.nodes = ["run", "analyze", "save"].enumerated().map { order, name in
            Fixture.node(name, order: order, syntax: [name])
        }
        fixture.old.body = Fixture.syntax("body", [
            statement("detach", try: "try1", identifiers: ["task"]),
            statement("report", try: "try2", identifiers: ["base", "target", "files", "comparison"]),
            statement("store", try: "try3", identifiers: ["label"])
        ])
        fixture.new.body = Fixture.syntax("body'", [
            statement("run", try: "try1'", identifiers: ["run-call"]),
            statement("analyze", try: "try2'", identifiers: ["limits", "scopes", "comparison'"]),
            statement("save", try: "try3'", identifiers: ["label'"])
        ])
        fixture.mappings = [("body", "body'")]
            + ["try1", "try-try1", "comparison", "try3", "try-try3", "label"].map { ($0, $0 + "'") }

        XCTAssertEqual(try Fixture.statementSummary(fixture.build()), [
            "detach→– removed",
            "report→– removed",
            "store→save modified",
            "–→analyze added",
            "–→run added"
        ])
    }

    func testLabelFallbackNeedsOneCandidateOnEachSide() throws {
        typealias Fixture = PairingFixture
        var fixture = Fixture()
        fixture.old.nodes = [
            Fixture.node("retry1", label: "retry()", order: 0),
            Fixture.node("retry2", label: "retry()", order: 1),
            Fixture.node("log", label: "log()", order: 2),
            Fixture.node("cond", .condition, label: "ready", order: 3)
        ]
        fixture.new.nodes = [
            Fixture.node("retry'", label: "retry()", order: 0),
            Fixture.node("log'", label: "log()", order: 1),
            Fixture.node("cond'", label: "ready", order: 2)
        ]

        XCTAssertEqual(try Fixture.statementSummary(fixture.build()), [
            "cond→– removed",
            "log→log' retained",
            "retry1→– removed",
            "retry2→– removed",
            "–→cond' added",
            "–→retry' added"
        ])
    }
}
