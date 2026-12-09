import FlowDeltaCore
import XCTest

final class PR54ScriptAndSwiftTests: XCTestCase {
    func testSwiftProtocolWitnessNormalizesGenericBinders() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", #"""
            protocol P { func hit<T>(_ value: T) -> Int }
            extension P { func hit<U>(_ value: U) -> Int { 123 } }
            final class Implementation: P {}
            func run(_ p: any P) { _ = p.hit(1) }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> P.hit @ use.swift"]
        )
    }

    func testSwiftProtocolWitnessNormalizesBuiltinVoid() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", #"""
            protocol P { func hit() }
            extension P { func hit() -> Void {} }
            final class Implementation: P {}
            func run(_ p: any P) { _ = p.hit() }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> P.hit @ use.swift"]
        )
    }

    func testSwiftProtocolWitnessMatchesAConstrainedDefault() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", #"""
            protocol P { func hit() }
            extension P where Self: AnyObject { func hit() {} }
            final class Implementation: P {}
            func run(_ p: any P) { _ = p.hit() }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> P.hit @ use.swift"]
        )
    }

    func testCommonJSDefaultInitializerReadsTheOuterBinding() throws {
        let report = try analyzeMembers([
            ("lib.js", .javascript, "", #"""
            function run() { return 'outer'; }
            (function (value = (module.exports = {run})) { var run; })();
            """#),
            ("use.js", .javascript, "", #"""
            const m = require('./lib'); function consumer() { return m.run(); } console.log(consumer());
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["consumer"], members: ["run"]),
            ["consumer -> run @ lib.js"]
        )
    }

    func testCommonJSFactoryParameterShadowsThePrivateFunctionName() throws {
        let report = try analyzeMembers([
            ("lib.js", .javascript, "", #"""
            (function factory(factory) {
                if (typeof exports === 'object') module.exports = factory();
            })(function() { function run() { return 'run'; } return {run}; });
            """#),
            ("use.js", .javascript, "", #"""
            const m = require('./lib'); function consumer() { return m.run(); } console.log(consumer());
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["consumer"], members: ["run"]),
            ["consumer -> run @ lib.js"]
        )
    }

    func testWriteDetachedByAwaitOperandCanReachItsContinuation() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return 'Slow'; } }
            class Fast { charge() { return 'Fast'; } }

            async function run() {
                let item = new Slow();
                async function wrap() {
                    let ready = false;
                    async function set() { await 0; ready = true; }
                    await (set() && 0);
                    ready && (item = new Fast());
                }
                await wrap();
                return item.charge();
            }
            run().then(console.log);
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["charge"]),
            ["run -> ?charge"]
        )
    }

    func testGeneratorCreationIsTruthyAndItsBodyRemainsLazy() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return 'Slow'; } }
            class Fast { charge() { return 'Fast'; } }

            async function run() {
                let item = new Slow();
                async function* gen() { item = new Slow(); }
                function wrap() { return gen() && (item = new Fast()); }
                await wrap();
                return item.charge();
            }
            run().then(console.log);
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["charge"]),
            ["run -> Fast.charge @ use.js"]
        )
    }

    func testSwiftWitnessKeepsACustomVoidDistinctFromBuiltinVoid() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", """
            struct Void {}
            protocol P { func hit() }
            extension P { func hit() -> Void { Void() } }
            func run(_ p: any P) { p.hit() }
            """)
        ])
        XCTAssertEqual(try pr53Edges(report, callers: ["run"], members: ["hit"]), ["run -> ?hit"])
    }

    func testAwaitKeepsSynchronousThrowAndPromiseRejectionDistinct() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return 'Slow'; } }
            class Fast { charge() { return 'Fast'; } }
            async function syncThrow() {
                let item = new Slow();
                async function wrap() {
                    let ready = false;
                    async function set() { await 0; ready = true; }
                    function reject() { throw 0; }
                    try { await (set() && reject()); } catch { ready && (item = new Fast()); }
                }
                await wrap();
                return item.charge();
            }
            async function asyncReject() {
                let item = new Slow();
                async function wrap() {
                    let ready = false;
                    async function set() { await 0; ready = true; }
                    async function reject() { throw 0; }
                    try { await (set() && reject()); } catch { ready && (item = new Fast()); }
                }
                await wrap();
                return item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["asyncReject", "syncThrow"], members: ["charge"]),
            ["asyncReject -> ?charge", "syncThrow -> Slow.charge @ use.js"]
        )
    }
}
