import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// R2 (`controlContext`) on real builder graphs: what a changed context reaches, how branches are named, which
/// changes are blamed, and how R1 explanations name the side a statement was reached on.
final class ControlContextTests: XCTestCase {
    typealias Probe = CausalityProbe

    // MARK: Reach

    func testStatementsUnderADecisionAfterAnEarlyReturnAreAffected() throws {
        let function = try Probe.function(Self.settle(returning: false), Self.settle(returning: true))

        XCTAssertEqual(Probe.affected(function), [
            "expedite(order) [controlContext]",
            "if order.isRush [controlContext]",
            "record(order) [controlContext]",
            "return 1 [controlContext]"
        ])
        let expedite = try Probe.node("expedite(order)", in: function)
        XCTAssertEqual(Probe.triggers(of: expedite, in: function), ["return 0"])
        XCTAssertEqual(expedite.causality.map(\.explanation), [
            "Control context changed: runs under if order.isRush, whose control context changed."
        ])
    }

    // MARK: Branches

    func testStatementAppendedAfterAnEarlyReturnInALoopLeavesTheLoopAlone() throws {
        let old = """
        func find(values: [Int], key: Int) -> Int {
            for value in values {
                if value == key {
                    return value
                }
            }
            return -1
        }
        """
        let new = old.replacingOccurrences(of: "        }\n    }", with: "        }\n        count(value)\n    }")
        let function = try Probe.function(old, new)

        XCTAssertEqual(function.nodes.filter { $0.state == .added }.map(Probe.label(of:)), ["count(value)"])
        XCTAssertEqual(Probe.affected(function), [])
    }

    func testElseAddedToATrailingIfInALoopLeavesTheLoopAlone() throws {
        let old = """
        func scan(values: [Int]) {
            for value in values {
                if value > 0 {
                    use(value)
                }
            }
        }
        """
        let new = old.replacingOccurrences(
            of: "use(value)\n        }",
            with: "use(value)\n        } else {\n            skip(value)\n        }"
        )
        let function = try Probe.function(old, new)

        XCTAssertEqual(Probe.affected(function), [])
    }

    // MARK: Blame

    func testTryIsNotAJumpWhenBlamingAnEarlyReturn() throws {
        let function = try Probe.function(
            Self.audit(added: ""),
            Self.audit(added: "\n        try audit(order)\n        return 0")
        )

        let total = try Probe.node("let total = order.total", in: function)
        XCTAssertEqual(total.state, .affected)
        XCTAssertEqual(Probe.triggers(of: total, in: function), ["return 0"])
    }

    func testTheEndOfASwiftCaseIsNotAJump() throws {
        let old = """
        func route(code: Int) -> Int {
            switch code {
            case 1:
                one()
            case 2:
                two()
            default:
                other()
            }
            after()
            return code
        }
        """
        let new = old.replacingOccurrences(of: "one()", with: "one(code)")
            .replacingOccurrences(of: "other()", with: "other()\n        return 0")
        let function = try Probe.function(old, new)

        let after = try Probe.node("after()", in: function)
        XCTAssertEqual(after.state, .affected)
        XCTAssertEqual(Probe.triggers(of: after, in: function), ["return 0"])
    }

    // MARK: Explanations

    func testStatementReachedOnlyInTheOldGraphNoLongerRunsUnderTheOldCondition() throws {
        let function = try Probe.function("""
        func run(level: Int) {
            if level > 1 {
                x()
            }
            y()
        }
        """, """
        func run(level: Int) {
            if level > 2 {
                y()
            }
            x()
        }
        """)

        let x = try Probe.node("x()", in: function)
        let y = try Probe.node("y()", in: function)
        XCTAssertEqual(x.causality.map(\.explanation), ["Control context changed: no longer runs under if level > 1."])
        XCTAssertEqual(y.causality.map(\.explanation), ["Control context changed: runs under if level > 2."])
    }

    // MARK: Helpers

    static func settle(returning: Bool) -> String {
        """
        func settle(order: Order) -> Int {
            if order.isCancelled {
                note(order)\(returning ? "\n        return 0" : "")
            }
            if order.isRush {
                expedite(order)
            }
            record(order)
            return 1
        }
        """
    }

    static func audit(added: String) -> String {
        """
        func settle(order: Order) throws -> Int {
            if order.isCancelled {
                note(order)\(added)
            }
            let total = order.total
            return total
        }
        """
    }
}
