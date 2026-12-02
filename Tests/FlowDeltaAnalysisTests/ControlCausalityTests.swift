import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Control causality: a retained statement is affected when a changed decision decides whether it runs (R1,
/// `controlDependence`), or when the decisions that decide it are no longer the same (R2, `controlContext`).
final class ControlCausalityTests: XCTestCase {
    typealias Probe = CausalityProbe

    // MARK: R1: control dependence

    func testChangedConditionAffectsOnlyTheStatementsItDecides() throws {
        let old = """
        func admit(queue: Queue, job: Job, capacity: Int) -> Bool {
            var admitted = false
            if queue.count < capacity {
                queue.push(job)
                admitted = true
            }
            audit(job, admitted)
            return admitted
        }
        """
        let function = try Probe.function(old, old.replacingOccurrences(of: "<", with: "<="))

        XCTAssertEqual(Probe.affected(function), [
            "admitted = true [controlDependence]",
            "queue.push(job) [controlDependence]"
        ])
        let push = try Probe.node("queue.push(job)", in: function)
        XCTAssertEqual(Probe.triggers(of: push, in: function), ["if queue.count <= capacity"])
        XCTAssertEqual(push.causality.map(\.basis), [.control])
        XCTAssertEqual(push.causality.map(\.explanation), [
            "Control context changed: runs under if queue.count <= capacity."
        ])
        XCTAssertEqual(push.causality.map(\.symbol), [nil])
    }

    func testChangedLoopHeaderAffectsItsBodyButNotTheCodeAfterTheLoop() throws {
        let old = """
        func checksum(bytes: [UInt8], count: Int) -> Int {
            var sum = 0
            for index in 0 ..< count {
                sum = (sum + Int(bytes[index])) % 255
            }
            return sum
        }
        """
        let function = try Probe.function(old, old.replacingOccurrences(of: "..< count", with: "..< count - 1"))

        XCTAssertEqual(Probe.affected(function), [
            "sum = (sum + Int(bytes[index])) % 255 [controlDependence, definitionChanged]"
        ])
        Probe.assertNoStructuralNodeIsAffected(function)
    }

    func testDependenceIsTransitiveThroughUnchangedDecisions() throws {
        let old = """
        func run(level: Int, b: Bool) {
            if level > 1 {
                if b {
                    x()
                }
                y()
            }
            z()
        }
        """
        let function = try Probe.function(old, old.replacingOccurrences(of: "level > 1", with: "level > 2"))

        XCTAssertEqual(Probe.affected(function), [
            "if b [controlDependence]",
            "x() [controlDependence]",
            "y() [controlDependence]"
        ])
        XCTAssertEqual(try Probe.triggers(of: Probe.node("x()", in: function), in: function), ["if level > 2"])
    }

    func testRemovedConditionAffectsTheStatementsItUsedToDecide() throws {
        let function = try Probe.function("""
        func run(flag: Bool) {
            if flag {
                x()
            }
            y()
        }
        """, """
        func run(flag: Bool) {
            x()
            y()
        }
        """)

        XCTAssertEqual(Probe.affected(function), ["x() [controlDependence]"])
        let call = try Probe.node("x()", in: function)
        XCTAssertEqual(Probe.triggers(of: call, in: function), ["if flag"])
        XCTAssertEqual(call.causality.map(\.explanation), ["Control context changed: no longer runs under if flag."])
    }

    func testNoisyConditionNeverPropagates() throws {
        let function = try Probe.function("""
        func run(a: Int, b: Int) {
            if a>b {
                x()
            }
            y(1)
        }
        """, """
        func run(a: Int, b: Int) {
            if a > b {
                x()
            }
            y(2)
        }
        """)

        let condition = try Probe.node("if a > b", in: function)
        XCTAssertEqual(condition.state, .modified)
        XCTAssertNotNil(condition.noise)
        XCTAssertEqual(Probe.affected(function), [])
    }

    func testChangedCaseAffectsOnlyItsOwnBody() throws {
        let old = """
        func name(of code: Int) -> String {
            var text = "other"
            switch code {
            case 1:
                text = "one"
            case 2:
                text = "two"
            default:
                log(code)
            }
            return text
        }
        """
        let function = try Probe.function(old, old.replacingOccurrences(of: "case 1:", with: "case 1, 3:"))

        XCTAssertEqual(Probe.affected(function), ["text = \"one\" [controlDependence]"])
    }

    func testImplicitTryIsNotABranch() throws {
        let old = """
        func run(flag: Bool) {
            do {
                if flag {
                    log()
                }
                try load()
                save()
            } catch {
                report()
            }
            finish()
        }
        """
        let function = try Probe.function(old, old.replacingOccurrences(of: "if flag", with: "if !flag"))

        XCTAssertEqual(Probe.affected(function), ["log() [controlDependence]"])
        Probe.assertNoStructuralNodeIsAffected(function)
        let doEntry = function.nodes.first { $0.new?.synthesis?.role == FlowNodeSynthesis.doEntry }
        XCTAssertEqual(doEntry?.state, .retained, "a `do` entry is structural: never affected, never a trigger")
    }

    // MARK: R2: control context

    func testEarlyReturnUnderUnchangedConditionAffectsTheStatementsAfterIt() throws {
        let function = try Probe.function(Self.settle(returning: false), Self.settle(returning: true))

        XCTAssertEqual(Probe.affected(function), [
            "ledger.record(total) [controlContext]",
            "let total = order.total [controlContext]",
            "return total [controlContext]"
        ])
        let record = try Probe.node("ledger.record(total)", in: function)
        XCTAssertEqual(Probe.triggers(of: record, in: function), ["return 0"])
        XCTAssertEqual(record.causality.map(\.explanation), [
            "Control context changed: now depends on if order.isCancelled."
        ])
        XCTAssertEqual(try Probe.node("ledger.note(\"cancelled\")", in: function).state, .retained)
    }

    func testRemovedEarlyReturnAffectsTheStatementsAfterIt() throws {
        let function = try Probe.function(Self.settle(returning: true), Self.settle(returning: false))

        XCTAssertEqual(Probe.affected(function), [
            "ledger.record(total) [controlContext]",
            "let total = order.total [controlContext]",
            "return total [controlContext]"
        ])
        let record = try Probe.node("ledger.record(total)", in: function)
        XCTAssertEqual(Probe.triggers(of: record, in: function), ["return 0"])
        XCTAssertEqual(record.causality.map(\.explanation), [
            "Control context changed: no longer depends on if order.isCancelled."
        ])
    }

    func testBreakAddedInLoopAffectsTheRestOfTheBodyAndTheLoop() throws {
        let old = """
        func scan(values: [Int]) -> Int {
            var total = 0
            for value in values {
                if value < 0 {
                    log(value)
                }
                total += value
            }
            return total
        }
        """
        let new = old.replacingOccurrences(of: "log(value)\n", with: "log(value)\n            break\n")
        let function = try Probe.function(old, new)

        let affected = Probe.affected(function)
        XCTAssertTrue(affected.contains("total += value [controlContext]"), "\(affected)")
        XCTAssertTrue(affected.allSatisfy { $0.hasSuffix("[controlContext]") }, "\(affected)")
        XCTAssertFalse(affected.contains { $0.hasPrefix("return") || $0.hasPrefix("log") }, "\(affected)")
        Probe.assertNoStructuralNodeIsAffected(function)
    }

    func testStatementsAddedInSequenceAffectNothing() throws {
        let function = try Probe.function("""
        func run(flag: Bool) {
            a()
            if flag {
                b()
            }
            c()
        }
        """, """
        func run(flag: Bool) {
            a()
            prepare()
            if flag {
                b()
                trace()
            }
            c()
        }
        """)

        XCTAssertEqual(Probe.affected(function), [])
    }

    // MARK: Helpers

    static func settle(returning: Bool) -> String {
        """
        func settle(order: Order, ledger: Ledger) -> Int {
            if order.isCancelled {
                ledger.note("cancelled")\(returning ? "\n        return 0" : "")
            }
            let total = order.total
            ledger.record(total)
            return total
        }
        """
    }
}
