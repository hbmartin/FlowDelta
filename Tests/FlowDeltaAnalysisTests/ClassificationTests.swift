@testable import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Function classifications describe real control changes only: noise never classifies, and each kind needs the
/// change that names it.
final class ClassificationTests: XCTestCase {
    typealias Probe = CausalityProbe
    typealias Fixture = PairingFixture

    // MARK: Noise

    func testNoisyDecisionsClassifyNothing() throws {
        let function = try Probe.function("""
        func run(a: Int, b: Int) {
            if a>b {
                x()
            }
            for i in 0..<a {
                y(i)
            }
            z(1)
        }
        """, """
        func run(a: Int, b: Int) {
            if a > b {
                x()
            }
            for i in 0 ..< a {
                y(i)
            }
            z(2)
        }
        """)

        XCTAssertEqual(function.nodes.filter { $0.noise != nil }.count, 2)
        XCTAssertEqual(function.classifications, [])
    }

    // MARK: Conditions

    func testModifiedConditionIsAConditionChange() throws {
        let old = "func run(a: Int) {\n    if a > 1 {\n        x()\n    }\n}\n"
        let function = try Probe.function(old, old.replacingOccurrences(of: "a > 1", with: "a > 2"))

        XCTAssertEqual(function.classifications, [.conditionChanged])
    }

    func testAddedAndRemovedDecisionsInOneRegionAreAConditionChange() throws {
        var fixture = Self.replacedDecision()
        fixture.old.regions = [Fixture.region(.if, owner: "ifa", entry: "c", nodes: ["c", "a"])]
        fixture.new.regions = [Fixture.region(.if, owner: "ifb", entry: "c'", nodes: ["c'", "a'"])]

        let delta = try fixture.build()

        XCTAssertEqual(Fixture.statementSummary(delta), ["a→a' affected", "c→– removed", "–→c' added"])
        XCTAssertEqual(delta.classifications, [.branchAdded, .branchRemoved, .conditionChanged])
    }

    func testAddedAndRemovedDecisionsInDifferentRegionsAreNot() throws {
        var fixture = Self.replacedDecision()
        // The new decision sits inside a `do` the old one was outside of.
        fixture.new.nodes.append(Fixture.node("do'", label: "do", order: 0, synthesis: (role: "do-entry", owner: "do")))
        fixture.new.edges = [
            Fixture.edge("entry", "do'", .fallthrough),
            Fixture.edge("do'", "c'", .fallthrough),
            Fixture.edge("c'", "a'", .conditionTrue),
            Fixture.edge("c'", "exit", .conditionFalse),
            Fixture.edge("a'", "exit", .fallthrough)
        ]
        let outer = Fixture.region(.do, owner: "do", entry: "do'", nodes: ["do'", "c'", "a'"])
        let inner = Fixture.region(.if, owner: "ifb", entry: "c'", nodes: ["c'", "a'"])
        fixture.new.regions = [outer, FlowRegion(
            id: inner.id,
            kind: inner.kind,
            ownerSyntaxID: inner.ownerSyntaxID,
            entryID: inner.entryID,
            nodeIDs: inner.nodeIDs,
            parentID: outer.id
        )]

        let delta = try fixture.build()

        XCTAssertEqual(delta.classifications, [.branchAdded, .branchRemoved])
    }

    func testChangedCaseIsAConditionChange() throws {
        let old = """
        func run(code: Int) {
            switch code {
            case 1:
                x()
            default:
                y()
            }
        }
        """
        let function = try Probe.function(old, old.replacingOccurrences(of: "case 1:", with: "case 1, 2:"))

        XCTAssertEqual(function.classifications, [.conditionChanged])
    }

    // MARK: Loops

    func testModifiedLoopHeaderIsALoopChange() throws {
        let old = "func run(n: Int) {\n    for i in 0 ..< n {\n        use(i)\n    }\n}\n"
        let function = try Probe.function(old, old.replacingOccurrences(of: "..< n", with: "..< n - 1"))

        XCTAssertEqual(function.classifications, [.conditionChanged, .loopChanged])
    }

    func testStatementAddedInsideALoopBodyIsNotALoopChange() throws {
        let old = """
        func run(n: Int) {
            for i in 0 ..< n {
                prepare(i)
                use(i)
            }
        }
        """
        let new = old.replacingOccurrences(of: "prepare(i)", with: "prepare(i)\n        log(i)")
        let function = try Probe.function(old, new)

        XCTAssertEqual(function.classifications, [])
    }

    func testBackEdgeFromARemovedStatementIsALoopChange() throws {
        var fixture = Self.loop()
        fixture.old.nodes.append(Fixture.node("t", label: "tail()", order: 3, syntax: ["t"]))
        fixture.old.edges = Self.loopEdges(body: ["a", "t"])
        fixture.old.body = Fixture.syntax("body", [Fixture.syntax("h"), Fixture.syntax("a"), Fixture.syntax("t")])

        let delta = try fixture.build()

        XCTAssertEqual(Fixture.statementSummary(delta).filter { !$0.hasSuffix("retained") }, ["t→– removed"])
        XCTAssertEqual(delta.classifications, [.loopChanged])
    }

    func testBackEdgeBetweenUnchangedStatementsIsNotALoopChange() throws {
        var fixture = Self.loop()
        // Only the kind of the edge into the header changes; both of its ends are unchanged.
        fixture.new.edges = Self.loopEdges(body: ["a'"], suffix: "'")
            .filter { $0.kind != .loopBack } + [Fixture.edge("a'", "h'", .continueFlow)]

        let delta = try fixture.build()

        XCTAssertTrue(delta.edges.contains { $0.state == .removed && $0.old?.kind == .loopBack })
        XCTAssertEqual(delta.classifications, [])
    }

    // MARK: Error paths

    func testAddedThrowIsAnErrorPath() throws {
        let old = "func run(value: Int) throws -> Int {\n    let port = value % 65536\n    return port\n}\n"
        let new = old.replacingOccurrences(
            of: "    let port",
            with: "    if value < 0 {\n        throw PortError.negative\n    }\n    let port"
        )
        let function = try Probe.function(old, new)

        XCTAssertTrue(function.classifications.contains(.errorPathAdded), "\(function.classifications)")
    }

    func testStatementThatStartsToThrowIsAnErrorPath() throws {
        let old = "func run() throws {\n    load()\n    save()\n}\n"
        let function = try Probe.function(old, old.replacingOccurrences(of: "    load()", with: "    try load()"))

        XCTAssertEqual(function.classifications, [.errorPathAdded])
    }

    func testThrowEdgeMovedToANewCatchIsNotAnErrorPath() throws {
        let function = try Probe.function("""
        func run() throws {
            try load()
            save()
        }
        """, """
        func run() throws {
            do {
                try load()
            } catch {
                report(error)
            }
            save()
        }
        """)

        XCTAssertFalse(function.classifications.contains(.errorPathAdded), "\(function.classifications)")
    }

    // MARK: Early returns

    func testReturnThatSkipsStatementsIsEarly() throws {
        let function = try Probe.function(
            ControlCausalityTests.settle(returning: false),
            ControlCausalityTests.settle(returning: true)
        )

        XCTAssertEqual(function.classifications, [.earlyReturnAdded])
    }

    func testReturnInsideALoopIsEarly() throws {
        let old = """
        def find(values, key):
            for value in values:
                if value == key:
                    found(value)
            return None
        """
        let new = old.replacingOccurrences(of: "found(value)", with: "found(value)\n                return value")
        let function = try Probe.function(old, new, path: "find.py", language: .python)

        XCTAssertEqual(function.classifications, [.earlyReturnAdded])
    }

    func testFinalReturnIsNotEarly() throws {
        let old = "def run():\n    work()\n"
        let function = try Probe.function(old, old + "    return 1\n", path: "run.py", language: .python)

        XCTAssertEqual(function.classifications, [])
    }

    func testReturnsEndingEveryBranchOfTheLastStatementAreNotEarly() throws {
        let old = """
        def pick(flag):
            if flag:
                log("yes")
            else:
                log("no")
        """
        let new = old.replacingOccurrences(of: "log(\"yes\")", with: "log(\"yes\")\n        return 1")
            .replacingOccurrences(of: "log(\"no\")", with: "log(\"no\")\n        return 2")
        let function = try Probe.function(old, new, path: "pick.py", language: .python)

        XCTAssertEqual(function.nodes.filter { $0.state == .added }.count, 2)
        XCTAssertEqual(function.classifications, [])
    }

    func testReturnLabelsAreRecognizedByTheirKeyword() {
        XCTAssertTrue(MatchedFlowDeltaBuilder.isReturn("return"))
        XCTAssertTrue(MatchedFlowDeltaBuilder.isReturn("return 0;"))
        XCTAssertTrue(MatchedFlowDeltaBuilder.isReturn("return(value)"))
        XCTAssertFalse(MatchedFlowDeltaBuilder.isReturn("returnValue = 3"))
        XCTAssertFalse(MatchedFlowDeltaBuilder.isReturn("returns.append(x)"))
    }

    // MARK: Fixtures

    /// `if a { a() }` becoming `if b { a() }`, where the two conditions do not pair.
    static func replacedDecision() -> Fixture {
        var fixture = Fixture()
        fixture.old.nodes = [
            Fixture.node("c", .condition, label: "if a", order: 0, syntax: ["ifa"]),
            Fixture.node("a", label: "a()", order: 1, syntax: ["a"])
        ]
        fixture.new.nodes = [
            Fixture.node("c'", .condition, label: "if b", order: 0, syntax: ["ifb"]),
            Fixture.node("a'", label: "a()", order: 1, syntax: ["a'"])
        ]
        func edges(_ suffix: String) -> [FlowEdge] {
            [
                Fixture.edge("entry", "c\(suffix)", .fallthrough),
                Fixture.edge("c\(suffix)", "a\(suffix)", .conditionTrue),
                Fixture.edge("c\(suffix)", "exit", .conditionFalse),
                Fixture.edge("a\(suffix)", "exit", .fallthrough)
            ]
        }
        fixture.old.edges = edges("")
        fixture.new.edges = edges("'")
        fixture.old.body = Fixture.syntax("body", [Fixture.syntax("ifa", [Fixture.syntax("a")])])
        fixture.new.body = Fixture.syntax("body'", [Fixture.syntax("ifb", [Fixture.syntax("a'")])])
        fixture.mappings = [("body", "body'"), ("a", "a'")]
        return fixture
    }

    /// `while h { a() }` on both sides, every node paired.
    static func loop() -> Fixture {
        var fixture = Fixture()
        fixture.old.nodes = [
            Fixture.node("h", .condition, label: "while h", order: 0, syntax: ["h"]),
            Fixture.node("a", label: "a()", order: 1, syntax: ["a"])
        ]
        fixture.new.nodes = [
            Fixture.node("h'", .condition, label: "while h", order: 0, syntax: ["h'"]),
            Fixture.node("a'", label: "a()", order: 1, syntax: ["a'"])
        ]
        fixture.old.edges = loopEdges(body: ["a"])
        fixture.new.edges = loopEdges(body: ["a'"], suffix: "'")
        fixture.old.body = Fixture.syntax("body", [Fixture.syntax("h"), Fixture.syntax("a")])
        fixture.new.body = Fixture.syntax("body'", [Fixture.syntax("h'"), Fixture.syntax("a'")])
        fixture.mappings = [("body", "body'"), ("h", "h'"), ("a", "a'")]
        return fixture
    }

    /// A loop headed by `h` whose body runs `body` in order and loops back from its last statement.
    static func loopEdges(body: [String], suffix: String = "") -> [FlowEdge] {
        let header = "h\(suffix)"
        var edges = [
            Fixture.edge("entry", header, .fallthrough),
            Fixture.edge(header, body[0], .conditionTrue),
            Fixture.edge(header, "exit", .conditionFalse)
        ]
        for (from, to) in zip(body, body.dropFirst()) {
            edges.append(Fixture.edge(from, to, .fallthrough))
        }
        edges.append(Fixture.edge(body[body.count - 1], header, .loopBack))
        return edges
    }
}
