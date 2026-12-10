import FlowDeltaCore
import XCTest

final class PR55ScriptAndSwiftTests: XCTestCase {
    func testGeneratorDefaultsRunBeforeTheIteratorIsReturned() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() { return 'Slow'; } }
            class Fast { charge() { return 'Fast'; } }

            async function run() {
                let item = new Slow();
                function* gen(x = (item = new Fast())) {}
                function wrap() { return gen() || (item = new Fast()); }
                await wrap();
                return item.charge();
            }
            async function supplied() {
                let item = new Slow();
                function* gen(x = (item = new Fast())) { item = new Fast(); }
                function wrap() { return gen(1) || (item = new Fast()); }
                await wrap();
                return item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "supplied"], members: ["charge"]),
            ["run -> Fast.charge @ use.js", "supplied -> Slow.charge @ use.js"]
        )
    }

    func testFactoryDefaultCanReplaceTheExportFactory() throws {
        let report = try analyzeMembers([
            ("lib.js", .javascript, "", #"""
            function alternate() { return "alternate"; }
            function replacement() { return {run: alternate}; }
            (function factory(factory, unused = (factory = replacement)) {
                if (typeof exports === 'object') module.exports = factory();
            })(function() { function run() { return "original"; } return {run}; });
            """#),
            ("use.js", .javascript, "", #"""
            const m = require('./lib'); function consumer() { return m.run(); } console.log(consumer());
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["consumer"], members: ["run"]),
            ["consumer -> ?run"]
        )
    }

    func testSuppliedArgumentSkipsTheFactoryRebindingDefault() throws {
        let report = try analyzeMembers([
            ("lib.js", .javascript, "", #"""
            function alternate() { return "alternate"; }
            function replacement() { return {run: alternate}; }
            (function factory(factory, unused = (factory = replacement)) {
                if (typeof exports === 'object') module.exports = factory();
            })(function() { function run() { return "original"; } return {run}; }, 0);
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

    func testUnrelatedDefaultPreservesTheExportFactory() throws {
        let report = try analyzeMembers([
            ("lib.js", .javascript, "", #"""
            function alternate() { return "alternate"; }
            function replacement() { return {run: alternate}; }
            (function factory(factory, unused = 0) {
                if (typeof exports === 'object') module.exports = factory();
            })(function() { function run() { return "original"; } return {run}; });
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

    func testTupleParameterLabelsDistinguishProtocolOverloads() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", #"""
            protocol P { func hit<T>(_ value: (T: Int, payload: T)) -> Int }
            extension P { func hit<U>(_ value: (U: Int, payload: U)) -> Int { 20 } }
            struct Impl: P { func hit<T>(_ value: (T: Int, payload: T)) -> Int { 10 } }
            func run(_ p: any P) -> Int { p.hit((U: 0, payload: 1)) }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> ?hit"]
        )
    }

    func testAmbiguousAliasStillShadowsBuiltinVoid() throws {
        let report = try analyzeMembers([
            ("Sources/A/Use.swift", .swift, "", #"""
            struct Payload {}
            typealias Void = Payload
            protocol P { func hit() }
            extension P { func hit() -> Void { Payload() } }
            func run(_ p: any P) -> Payload { p.hit() }
            """#),
            ("Sources/B/Other.swift", .swift, "", #"""
            struct Other {}
            typealias Void = Other
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> ?hit"]
        )
    }

    func testAssociatedTypeShadowsBuiltinVoid() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", #"""
            protocol P { associatedtype Void; func hit() -> Void }
            extension P { func hit() { print("extension") } }
            struct Impl: P { func hit() -> Int { 3 } }
            func run(_ p: any P) { let result: () = p.hit(); print(result) }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> ?hit"]
        )
    }

    func testGeneratorParameterPresenceAndThrowsBeforeBody() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", #"""
            class Slow { charge() {} }
            class Fast { charge() {} }

            async function explicitUndefined() {
                let item = new Slow();
                function* gen(ready, [value = ready && (item = new Fast())] = []) {}
                function wrap() { return gen(true, undefined); }
                await wrap();
                item.charge();
            }

            async function explicitNull() {
                let item = new Slow();
                function* gen(value = (item = new Fast())) {}
                function wrap() { return gen(null); }
                await wrap();
                item.charge();
            }

            async function optional(flag) {
                let item = new Slow();
                function* gen(value = (item = new Fast())) {}
                function wrap() { return gen(flag); }
                await wrap();
                item.charge();
            }

            async function throwing() {
                let item = new Slow();
                async function* gen({} = null) { item = new Fast(); }
                function wrap() {
                    try {
                        gen();
                        item = new Fast();
                    } catch {
                        return;
                    }
                }
                await wrap();
                item.charge();
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["explicitNull", "explicitUndefined", "optional", "throwing"],
                members: ["charge"]
            ),
            [
                "explicitNull -> Slow.charge @ use.js",
                "explicitUndefined -> Fast.charge @ use.js",
                "optional -> ?charge",
                "throwing -> Slow.charge @ use.js"
            ]
        )
    }

    func testSwiftVoidShadowingFollowsProtocolInheritance() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", #"""
            protocol Parent { associatedtype Void }
            protocol P: AnyObject, Parent { func hit() -> Void }
            extension P { func hit() {} }
            final class Implementation: P { func hit() -> Int { 3 } }
            func run(_ p: any P) { let _: () = p.hit() }

            protocol Q { associatedtype Void; func hit() -> Swift.Void }
            extension Q { func hit() -> () {} }
            func qualified(_ q: any Q) { q.hit() }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["qualified", "run"], members: ["hit"]),
            ["qualified -> Q.hit @ use.swift", "run -> ?hit"]
        )
    }

    func testSwiftTupleResultLabelsDistinguishProtocolOverloads() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", #"""
            protocol P { func hit<T>(_ value: T) -> (T: Int, payload: T) }
            extension P { func hit<U>(_ value: U) -> (U: Int, payload: U) { (0, value) } }
            func run(_ p: any P) -> (U: Int, payload: Int) { p.hit(1) }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> ?hit"]
        )
    }

    func testSwiftWitnessCanonicalizesTypeAfterOwnershipModifier() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", #"""
            protocol P { func hit<T>(_ value: inout T) -> Int }
            extension P { func hit<U>(_ value: inout U) -> Int { 20 } }
            struct Implementation: P {}
            func run(_ p: any P) -> Int {
                var value = 1
                return p.hit(&value)
            }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> P.hit @ use.swift"]
        )
        for (modifier, generics) in [
            ("borrowing", ("<T>", "<U>")), ("consuming", ("<T>", "<U>")), ("repeat each", ("<each T>", "<each U>"))
        ] {
            let modified = try analyzeMembers([
                ("use.swift", .swift, "", """
                protocol P { func hit\(generics.0)(_ value: \(modifier) T) -> Int }
                extension P { func hit\(generics.1)(_ value: \(modifier) U) -> Int { 20 } }
                struct Implementation: P {}
                func run(_ p: any P) -> Int { p.hit(1) }
                """)
            ])
            XCTAssertEqual(
                try pr53Edges(modified, callers: ["run"], members: ["hit"]),
                ["run -> P.hit @ use.swift"],
                modifier
            )
        }
    }

    func testUnresolvedAliasTargetStillShadowsBuiltinVoid() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", #"""
            typealias Void=[Int]
            protocol P { func hit() }
            extension P { func hit() -> Void { [] } }
            func run(_ p: any P) -> [Int] { p.hit() }
            """#)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run"], members: ["hit"]),
            ["run -> ?hit"]
        )
    }
}
