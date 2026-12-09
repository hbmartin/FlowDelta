import FlowDeltaCore
import XCTest

final class PR53CallControlTests: XCTestCase {
    func testReplayBoundariesRetainTheSelectedEffects() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            class Slow { charge() { return "Slow"; } }
            class Fast { charge() { return "Fast"; } }

            async function patternLoop() {
                let item = new Slow();
                const change = () => { item = new Fast(); };
                function wrap() {
                    for (const [update = change] of [[]]) { update(); break; }
                }
                await wrap();
                return item.charge();
            }
            async function ternaryValue(left) {
                let item = new Slow();
                async function update() { await 0; item = new Fast(); }
                async function alternate() { await 0; item = new Fast(); }
                async function wrap() { return (left ? update() : alternate()) || 0; }
                await wrap();
                return item.charge();
            }
            async function originalThenReplacement() {
                let item = new Slow();
                async function original() { await 0; await 0; }
                async function replacement() { await 0; item = new Fast(); }
                async function wrap() {
                    try { return original(); }
                    finally { await 0; return replacement(); }
                }
                await wrap();
                return item.charge();
            }
            async function nestedAdoption() {
                let item = new Slow();
                async function update() { await 0; item = new Fast(); }
                async function original() { await 0; return update(); }
                async function wrap() {
                    try { return original(); }
                    finally { await 0; }
                }
                await wrap();
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["patternLoop", "ternaryValue", "originalThenReplacement", "nestedAdoption"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "nestedAdoption -> ?charge",
                "originalThenReplacement -> Fast.charge @ use.js",
                "patternLoop -> Fast.charge @ use.js",
                "ternaryValue -> ?charge"
            ]
        )
    }

    func testCallablesWriteGlobalsOnlyWhenTheirBodiesMayRun() throws {
        let report = try analyzeMembers([
            ("use.py", .python, "", """
            class A:
                def hit(self): return "A"
            class B:
                def hit(self): return "B"

            def mutate():
                global current
                current = B()
            def consume(*, action):
                return action()
            def ignore(*, action):
                return 0
            def called():
                global current
                current = A()
                consume(action=mutate)
                return current.hit()
            def ignored():
                global current
                current = A()
                ignore(action=mutate)
                return current.hit()
            async def deferred():
                global current
                current = B()
            async def awaited():
                global current
                current = A()
                first = deferred()
                second = first
                await second
                return current.hit()
            def creation():
                global current
                current = A()
                deferred()
                return current.hit()
            def manager(resource):
                x = A()
                replacement = B()
                try:
                    with resource:
                        x = replacement
                        raise ValueError()
                except ValueError:
                    x = replacement
                return x.hit()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["called", "ignored", "awaited", "creation", "manager"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "awaited -> ?hit",
                "called -> ?hit",
                "creation -> A.hit @ use.py",
                "ignored -> A.hit @ use.py",
                "manager -> B.hit @ use.py"
            ]
        )
    }

    func testFactoryBindingIsTakenAtTheCall() throws {
        let report = try analyzeMembers([
            ("lib.js", .javascript, "", """
            function wrong() {}
            (function(f) {
                if ('object' === typeof exports) module.exports = f();
                f = function() { return {run: wrong}; };
            })(function() { function actual() {} return {run: actual}; });
            """),
            ("shadowed.js", .javascript, "", """
            function wrong() {}
            (function(f) {
                if (typeof exports === 'object') {
                    const f = function() { return {run: wrong}; };
                    module.exports = f();
                }
            })(function() { function initial() {} return {run: initial}; });
            """),
            ("use.js", .javascript, "", """
            const late = require('./lib');
            const shadowed = require('./shadowed');
            function run() { late.run(); }
            function localShadow() { shadowed.run(); }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run", "localShadow"],
                members: ["run", "wrong", "actual", "initial"]
            ),
            [
                "localShadow -> ?run",
                "run -> actual @ lib.js"
            ]
        )
    }

    func testDecoratedAsyncFactoriesExposeTheirAwaitedResult() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", """
            class Product:
                def save(self): pass
            class Factory:
                @staticmethod
                async def make() -> Product: return Product()
            """),
            ("use.py", .python, "", """
            from lib import Factory
            def noAwait():
                job = Factory.make()
                return job.save()
            async def withAwait():
                job = await Factory.make()
                return job.save()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["noAwait", "withAwait"],
                members: ["hit", "save", "charge", "foo", "run"]
            ),
            [
                "noAwait -> ?save",
                "withAwait -> Product.save @ lib.py"
            ]
        )
    }
}
