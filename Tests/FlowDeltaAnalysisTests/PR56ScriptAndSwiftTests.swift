import FlowDeltaCore
import XCTest

final class PR56ScriptAndSwiftTests: XCTestCase {
    func testStructuredGeneratorArgumentsAreCapturedInEvaluationOrder() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() {} }
            class Fast { charge() {} }

            async function direct() {
                let ready = false;
                let item = new Slow();
                function* gen([before], last, next = before && (item = new Fast())) {}
                await gen([ready], ready = true);
                item.charge();
            }
            async function nested() {
                let ready = true;
                let item = new Slow();
                function* gen({before}, last, next = before && (item = new Fast())) {}
                function wrap() { return gen({before: ready}, ready = false); }
                await wrap();
                item.charge();
            }
            async function positive() {
                let ready = true;
                let item = new Slow();
                function* gen({before}, last, next = before && (item = new Fast())) {}
                await gen({before: ready}, ready = false);
                item.charge();
            }
            async function loop() {
                let ready = false;
                let item = new Slow();
                function* gen([before], last, next = before && (item = new Fast())) {}
                for (let i = 0; i < 1; i++) {
                    ready = false;
                    await gen([ready, ready = true], ready = true);
                }
                item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["direct", "loop", "nested", "positive"], members: ["charge"]),
            [
                "direct -> Slow.charge @ use.js", "loop -> Slow.charge @ use.js",
                "nested -> Fast.charge @ use.js", "positive -> Fast.charge @ use.js"
            ]
        )
    }

    func testGeneratorFormalsStayUninitializedDuringDeferredReplay() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() {} }
            class Fast { charge() {} }

            async function run() {
                let item = new Slow();
                function* gen(a = (b, item = new Fast()), b) {}
                function cb() { try { gen(); } catch {} }
                function wrap() { return dispatch(cb); }
                await wrap();
                item.charge();
            }
            async function initialized() {
                let item = new Slow();
                function* gen(b, a = (b, item = new Fast())) {}
                function cb() { gen(1); }
                function wrap() { return dispatch(cb); }
                await wrap();
                item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["initialized", "run"], members: ["charge"]),
            ["initialized -> ?charge", "run -> Slow.charge @ use.js"]
        )
    }

    func testGeneratorRestFormalsAndPromiseExecutorSupplyActualValues() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() {} }
            class Fast { charge() {} }

            async function supplied() {
                let item = new Slow();
                function* gen(...[value = (item = new Fast())]) {}
                function wrap() { return gen(1); }
                await wrap();
                item.charge();
            }
            async function empty() {
                let item = new Slow();
                function* gen(...[value = (item = new Fast())]) {}
                function wrap() { return gen(); }
                await wrap();
                item.charge();
            }
            function executor() {
                let item = new Slow();
                void new Promise(function* (resolve = (item = new Fast()), reject = (item = new Fast())) {});
                item.charge();
            }
            function third() {
                let item = new Slow();
                void new Promise(function* (resolve, reject, extra = (item = new Fast())) {});
                item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["empty", "executor", "supplied", "third"], members: ["charge"]),
            [
                "empty -> Fast.charge @ use.js", "executor -> Slow.charge @ use.js",
                "supplied -> Slow.charge @ use.js", "third -> Fast.charge @ use.js"
            ]
        )
    }

    func testDefaultCallablesAndGeneratorFormalsRemainVisibleDuringReplay() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() {} }
            class Fast { charge() {} }

            async function omitted() {
                let item = new Slow();
                function* gen(x = (() => { item = new Fast(); })()) {}
                function wrap() { return gen(); }
                await wrap();
                item.charge();
            }
            async function supplied() {
                let item = new Slow();
                function* gen(x = (() => { item = new Fast(); })()) {}
                function wrap() { return gen(1); }
                await wrap();
                item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["omitted", "supplied"], members: ["charge"]),
            ["omitted -> Fast.charge @ use.js", "supplied -> Slow.charge @ use.js"]
        )
    }

    func testWideningFollowsGeneratorFormalsAtAndBeyondTheReplayDepth() throws {
        func chain(_ name: String, depth: Int, generator: String) -> String {
            let helpers = (0 ..< depth).map { "function f\($0)() { return f\($0 + 1)(); }" }
                .joined(separator: "\n")
            return """
            async function \(name)() {
                let item = new Slow();
                \(generator)
                \(helpers)
                function f\(depth)() { return gen(); }
                await f0();
                item.charge();
            }
            """
        }
        let prelude = "class Slow { charge() {} }\nclass Fast { charge() {} }"
        let defaults = "function* gen(value = (item = new Fast())) {}"
        let source = [
            prelude,
            chain("shorter", depth: 15, generator: defaults),
            chain("longer", depth: 16, generator: defaults),
            chain("bodyOnly", depth: 16, generator: "function* gen() { item = new Fast(); }")
        ].joined(separator: "\n")
        let report = try analyzeMembers([("use.js", .javascript, "", source)])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["bodyOnly", "longer", "shorter"], members: ["charge"]),
            ["bodyOnly -> Slow.charge @ use.js", "longer -> ?charge", "shorter -> ?charge"]
        )
    }

    func testAsyncIteratorAdvancementStopsAtYieldAndSharesProgressAcrossAliases() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() {} }
            class Fast { charge() {} }

            async function direct() {
                let item = new Slow();
                async function* gen() { await 0; item = new Fast(); }
                await gen().next();
                item.charge();
            }
            async function created() {
                let item = new Slow();
                async function* gen() { await 0; item = new Fast(); }
                await gen();
                item.charge();
            }
            async function saved() {
                let item = new Slow();
                async function* gen() { await 0; item = new Fast(); }
                const it = gen();
                await it.next();
                item.charge();
            }
            async function first() {
                let item = new Slow();
                async function* gen() { yield 0; item = new Fast(); }
                const it = gen();
                await it.next();
                item.charge();
            }
            async function second() {
                let item = new Slow();
                async function* gen(ready) { yield 0; ready && (item = new Fast()); }
                const it = gen(true), alias = it;
                await it.next();
                await alias.next();
                item.charge();
            }
            async function replay() {
                let item = new Slow();
                async function* gen() { await 0; item = new Fast(); }
                async function wrap() { const it = gen(); await it.next(); }
                await wrap();
                item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["created", "direct", "first", "replay", "saved", "second"],
                members: ["charge"]
            ),
            [
                "created -> Slow.charge @ use.js", "direct -> Fast.charge @ use.js", "first -> Slow.charge @ use.js",
                "replay -> Fast.charge @ use.js", "saved -> Fast.charge @ use.js", "second -> Fast.charge @ use.js"
            ]
        )
    }

    func testAsyncIteratorCompletionAndUncertainAdvances() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() {} }
            class Fast { charge() {} }

            async function completed() {
                let item = new Slow();
                async function* gen() { item = new Fast(); }
                const iterator = gen();
                await iterator.next();
                item = new Slow();
                await iterator.next();
                item.charge();
            }
            async function conditional(flag) {
                let item = new Slow();
                async function* gen() { if (flag) yield 0; item = new Fast(); }
                await gen().next();
                item.charge();
            }
            async function join(flag) {
                let item = new Slow();
                async function* left() { item = new Fast(); }
                async function* right() {}
                const iterator = flag ? left() : right();
                await iterator.next();
                item.charge();
            }
            async function detached() {
                let item = new Slow();
                async function* gen() { await 0; item = new Fast(); yield 0; }
                const iterator = gen();
                void iterator.next();
                item.charge();
                await 0;
                item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["completed", "conditional", "detached", "join"], members: ["charge"]),
            [
                "completed -> Slow.charge @ use.js", "conditional -> ?charge",
                "detached -> ?charge", "detached -> Slow.charge @ use.js", "join -> ?charge"
            ]
        )
    }

    func testSwiftCanonicalizesBackticksInGenericBinderDeclarationsAndUses() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", #"""
            protocol First { func hit<T>(_ value: `T`) -> Int }
            extension First { func hit<U>(_ value: `U`) -> Int { 1 } }
            protocol Second { func hit<`T`>(_ value: T) -> Int }
            extension Second { func hit<U>(_ value: U) -> Int { 2 } }
            func escapedUse(_ p: any First) -> Int { p.hit(1) }
            func escapedDeclaration(_ p: any Second) -> Int { p.hit(1) }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["escapedDeclaration", "escapedUse"], members: ["hit"]),
            ["escapedDeclaration -> Second.hit @ use.swift", "escapedUse -> First.hit @ use.swift"]
        )
    }
}
