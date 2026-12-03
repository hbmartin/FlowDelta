@testable import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Function classifications describe real control changes only: noise never classifies, and each kind needs the
/// change that names it.
final class ClassificationTests: XCTestCase {
    typealias Probe = CausalityProbe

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

    func testConditionReplacedInPlaceIsAConditionChange() throws {
        let old = "func run(a: Int, list: [Int]) {\n    if a > 0 {\n        x()\n    }\n    y()\n}\n"
        let function = try Probe.function(old, old.replacingOccurrences(of: "a > 0", with: "list.isEmpty && ready()"))

        // A6 pairs the decision through the `if` statement GumTree maps, so the replaced condition is one modified
        // node rather than a removed and an added one.
        XCTAssertEqual(function.nodes.filter { $0.state == .added || $0.state == .removed }.count, 0)
        XCTAssertEqual(function.classifications, [.conditionChanged])
    }

    func testUnpairedConditionReplacedInPlaceIsAConditionChange() throws {
        let function = try Probe.function(Self.guarded(before: false), Self.replacedGuards(before: false))

        // One `if` gives way to two that share almost no tokens with it, so GumTree maps neither to it and the
        // decisions stay unpaired. The first new `if` takes the old one's place: same kind, region and predecessor.
        XCTAssertEqual(Self.changedDecisions(function), [
            "added if list.isEmpty && cache.count >= limit && !paused",
            "added if session.isExpired || token == nil",
            "removed if a > 0"
        ])
        XCTAssertEqual(function.classifications, [.branchAdded, .branchRemoved, .conditionChanged])
    }

    func testUnpairedConditionsAtDifferentPlacesAreNotAConditionChange() throws {
        let function = try Probe.function(Self.guarded(before: true), Self.replacedGuards(before: false))

        // The same decisions, but the old `if` came after `y()` and the new ones come before it: no shared anchor.
        XCTAssertEqual(Self.changedDecisions(function).count, 3)
        XCTAssertEqual(function.classifications, [.branchAdded, .branchRemoved])
    }

    func testConditionRemovedAboveAndLoopAddedBelowAreNotAConditionChange() throws {
        let function = try Probe.function("""
        func run(a: Int, list: [Int]) {
            if a > 0 {
                x()
            }
            y()
            z()
        }
        """, """
        func run(a: Int, list: [Int]) {
            x()
            y()
            for v in list {
                z(v)
            }
        }
        """)

        XCTAssertEqual(function.classifications, [.branchAdded, .branchRemoved, .loopChanged])
    }

    func testConditionsRemovedAndAddedInDifferentRegionsAreNotAConditionChange() throws {
        let function = try Probe.function("""
        func run(a: Int, list: [Int]) {
            if a > 0 {
                x()
            }
            for v in list {
                use(v)
            }
        }
        """, """
        func run(a: Int, list: [Int]) {
            x()
            for v in list {
                if v > 0 {
                    use(v)
                }
            }
        }
        """)

        XCTAssertEqual(function.classifications, [.branchAdded, .branchRemoved])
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

    func testEditedConditionOfATrailingIfInALoopIsNotALoopChange() throws {
        let old = """
        func run(items: [Item]) {
            for item in items {
                if item.isValid {
                    use(item)
                }
            }
        }
        """
        let function = try Probe.function(old, old.replacingOccurrences(of: "isValid", with: "isReady"))

        XCTAssertEqual(function.classifications, [.conditionChanged])
    }

    func testChangedHeaderOfALoopThatAlwaysExitsIsALoopChange() throws {
        let old = """
        func first(items: [Int]) -> Int {
            for item in items {
                return item
            }
            return 0
        }
        """
        let function = try Probe.function(old, old.replacingOccurrences(of: "in items", with: "in items.reversed()"))

        XCTAssertEqual(function.classifications, [.conditionChanged, .loopChanged])
    }

    func testChangedRepeatWhileConditionIsALoopChange() throws {
        let old = "func run(n: Int) {\n    var i = 0\n    repeat {\n        i += 1\n    } while i < n\n}\n"
        let function = try Probe.function(old, old.replacingOccurrences(of: "i < n", with: "i < n - 1"))

        XCTAssertEqual(function.classifications, [.conditionChanged, .loopChanged])
    }

    func testStatementAppendedToALoopBodyIsNotALoopChange() throws {
        let function = try Probe.function(Self.loop(body: "use(i)"), Self.loop(body: "use(i)\n        log(i)"))

        XCTAssertTrue(function.edges.contains { $0.state == .added && $0.new?.kind == .loopBack })
        XCTAssertEqual(function.classifications, [])
    }

    func testStatementRemovedFromTheEndOfALoopBodyIsNotALoopChange() throws {
        let function = try Probe.function(Self.loop(body: "use(i)\n        log(i)"), Self.loop(body: "use(i)"))

        XCTAssertEqual(function.classifications, [])
    }

    func testTrailingIfAddedToALoopBodyIsOnlyABranch() throws {
        let function = try Probe.function(
            Self.loop(body: "use(i)"),
            Self.loop(body: "use(i)\n        if i > 2 {\n            log(i)\n        }")
        )

        XCTAssertEqual(function.classifications, [.branchAdded])
    }

    func testElseAddedToATrailingIfInALoopIsNotALoopChange() throws {
        let body = "if i > 2 {\n            use(i)\n        }"
        let function = try Probe.function(
            Self.loop(body: body),
            Self.loop(body: body + " else {\n            skip(i)\n        }")
        )

        XCTAssertEqual(function.classifications, [])
    }

    func testDeferAddedToALoopBodyIsNotALoopChange() throws {
        let function = try Probe.function(
            Self.loop(body: "use(i)"),
            Self.loop(body: "defer { log(i) }\n        use(i)")
        )

        XCTAssertFalse(function.classifications.contains(.loopChanged), "\(function.classifications)")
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

    func testDeferAddedToAFunctionThatThrowsIsNotAnErrorPath() throws {
        let function = try Probe.function("""
        func run() throws {
            try load()
            save()
        }
        """, """
        func run() throws {
            defer { unlock() }
            try load()
            save()
        }
        """)

        XCTAssertTrue(function.edges.contains { $0.state == .added && $0.new?.kind == .throwFlow })
        XCTAssertFalse(function.classifications.contains(.errorPathAdded), "\(function.classifications)")
    }

    func testEditedTryWrappedInDoCatchIsNotAnErrorPath() throws {
        let function = try Probe.function("""
        func run(path: String) throws {
            try load(path)
            save()
        }
        """, """
        func run(path: String) throws {
            do {
                try self.load(path)
            } catch let error as DecodingError {
                report(error)
            }
            save()
        }
        """)

        XCTAssertEqual(try Probe.node("try self.load(path)", in: function).state, .modified)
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

    /// `if a > 0 { x() }` with `y()` after it, or before it.
    static func guarded(before: Bool) -> String {
        let decision = "    if a > 0 {\n        x()\n    }\n"
        return "func run(a: Int, list: [Int]) {\n" + (before ? "    y()\n" + decision : decision + "    y()\n") + "}\n"
    }

    /// Two long `if` statements, sharing almost no tokens with `guarded`'s, with `y()` after them, or before them.
    static func replacedGuards(before: Bool) -> String {
        let decisions = """
            if list.isEmpty && cache.count >= limit && !paused {
                reset(cache: cache, limit: limit)
            }
            if session.isExpired || token == nil {
                renew(session, using: credentials)
            }

        """
        let body = before ? "    y()\n" + decisions : decisions + "    y()\n"
        return "func run(a: Int, list: [Int]) {\n" + body + "}\n"
    }

    /// The added and removed decisions, as `state label`, sorted.
    static func changedDecisions(_ function: FunctionFlowDelta) -> [String] {
        function.nodes.filter { node in
            (node.state == .added || node.state == .removed) && (node.new ?? node.old)?.kind == .condition
        }.map { "\($0.state.rawValue) \(Probe.label(of: $0))" }.sorted()
    }

    /// `for i in 0 ..< n { body }`, with the body indented by eight spaces.
    static func loop(body: String) -> String {
        "func run(n: Int) {\n    for i in 0 ..< n {\n        \(body)\n    }\n}\n"
    }
}
