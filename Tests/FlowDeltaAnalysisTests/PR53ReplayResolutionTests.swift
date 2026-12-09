import FlowDeltaCore
import XCTest

final class PR53ReplayResolutionTests: XCTestCase {
    func testLogicalLeftCallDoesNotSkipAnAssignment() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            class Slow { charge() { return "Slow"; } }
            class Fast { charge() { return "Fast"; } }

            async function run() {
                let item = new Slow();
                function check() { return true; }
                function wrap() { return check() && (item = new Fast()); }
                await wrap();
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "run -> Fast.charge @ use.js"
            ]
        )
    }

    func testLogicalLeftCallDoesNotSkipTheSelectedInvocation() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            class Slow { charge() { return "Slow"; } }
            class Fast { charge() { return "Fast"; } }

            async function run() {
                let item = new Slow();
                function yes() { return true; }
                function change() { item = new Fast(); }
                function wrap() { return yes() && change(); }
                await wrap();
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "run -> Fast.charge @ use.js"
            ]
        )
    }

    func testLogicalSelectionPreservesShortCircuitAndPromises() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            class Slow { charge() { return "Slow"; } }
            class Fast { charge() { return "Fast"; } }

            async function then() {
                let item = new Slow();
                function choose() { return false; }
                const wrap = () => choose() || (item = new Fast());
                await wrap();
                return item.charge();
            }
            async function shortCircuit() {
                let item = new Slow();
                function choose() { return false; }
                const wrap = () => choose() ?? (item = new Fast());
                await wrap();
                return item.charge();
            }
            async function selectedPromise() {
                let item = new Slow();
                async function set() { await 0; item = new Fast(); }
                function wrap() { return set() || (item = new Slow()); }
                await wrap();
                return item.charge();
            }
            async function awaitedExpression() {
                let item = new Slow();
                async function set() { await 0; item = new Fast(); }
                async function wrap() { await (set() || (item = new Slow())); }
                await wrap();
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["then", "shortCircuit", "selectedPromise", "awaitedExpression"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "awaitedExpression -> Fast.charge @ use.js",
                "selectedPromise -> Fast.charge @ use.js",
                "shortCircuit -> Slow.charge @ use.js",
                "then -> Fast.charge @ use.js"
            ]
        )
    }

    func testIterationEvaluatesComputedTargetBeforeTheLoopBody() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            class Slow { charge() { return "Slow"; } }
            class Fast { charge() { return "Fast"; } }

            async function run() {
                let item = new Slow();
                const sink = {};
                function change() { item = new Fast(); return "key"; }
                function wrap() { for (sink[change()] of [1]) { break; } }
                await wrap();
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "run -> Fast.charge @ use.js"
            ]
        )
    }

    func testARepeatedSetterCanStillRunAfterTheCallerResumes() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            class Slow { charge() { return "Slow"; } }
            class Fast { charge() { return "Fast"; } }

            async function run() {
                let item = new Slow();
                function setFast() { item = new Fast(); }
                async function later() {
                    setFast();
                    await 0; await 0; await 0; await 0; await 0; await 0;
                    setFast();
                }
                async function wrap() {
                    try { return later(); }
                    finally { return 0; }
                }
                await wrap();
                item = new Slow();
                await 0; await 0; await 0; await 0; await 0; await 0;
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "run -> ?charge"
            ]
        )
    }

    func testInnerHandlerConsumesAnExceptionBeforeOuterFinally() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", """
            class A:
                def hit(self): return "A"
            class B:
                def hit(self): return "B"

            def run():
                original = A()
                x = original
                try:
                    raise ValueError()
                except ValueError:
                    try:
                        x = B()
                        raise RuntimeError()
                    except RuntimeError:
                        pass
                    x = original
                    return
                finally:
                    x.hit()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "run -> A.hit @ use.py"
            ]
        )
    }

    func testPendingReturnReceivesInnerFinalizerWrites() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", """
            class A:
                def hit(self): return "A"
            class B:
                def hit(self): return "B"

            def run():
                x = A()
                replacement = B()
                try:
                    raise ValueError()
                except ValueError:
                    try:
                        return
                    finally:
                        x = replacement
                finally:
                    x.hit()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "run -> B.hit @ use.py"
            ]
        )
    }

    func testCalledArgumentCanInvalidateAModuleClass() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", """
            class Current:
                @staticmethod
                def hit(): return "old"
            class New:
                @staticmethod
                def hit(): return "new"
            def swap():
                global Current
                Current = New
            def invoke(callback):
                callback()
            def run():
                invoke(swap)
                return Current.hit()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "run -> ?hit"
            ]
        )
    }

    func testKnownCalleeInvalidatesAnAlreadyTrackedGlobal() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", """
            class A:
                def hit(self): return "A"
            class B:
                def hit(self): return "B"

            def swap():
                global current
                current = B()
            def run():
                global current
                current = A()
                swap()
                return current.hit()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "run -> ?hit"
            ]
        )
    }
}
