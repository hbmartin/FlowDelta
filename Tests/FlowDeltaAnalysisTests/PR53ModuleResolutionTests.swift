import FlowDeltaCore
import XCTest

final class PR53ModuleResolutionTests: XCTestCase {
    func testRequireChoosesJavaScriptBeforeACommonJSSibling() throws {
        let report = try analyzeMembers([
            ("foo.js", .javascript, "", "export function RunJS() {} export {RunJS as run};"),
            ("foo.cjs", .javascript, "", "function RunCJS() {} module.exports = {run: RunCJS};"),
            ("use.js", .javascript, "", """
            const {run} = require('./foo');
                const {run: explicitRun} = require('./foo.cjs');
                export function use() { run(); }
                export function explicit() { explicitRun(); }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["use", "explicit"],
                members: ["run", "explicitRun", "RunJS", "RunCJS"],
                includeLine: true
            ),
            [
                "explicit -> RunCJS @ foo.cjs:1",
                "use -> RunJS @ foo.js:1"
            ]
        )
    }

    func testRequireKeepsUniqueTypeScriptSourceFallback() throws {
        let report = try analyzeMembers([
            ("only.ts", .typescript, "", "export function call() {}"),
            ("only/index.ts", .typescript, "", "export function other() {}"),
            ("explicit.cjs", .javascript, "", "exports.call = function Call() {}"),
            ("use.js", .javascript, "", """
            const {call} = require('./only');
                const unknown = require('./explicit');
                function run() { call(); }
                function implicitCJS() { unknown.call(); }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run", "implicitCJS"],
                members: ["call", "other", "Call"]
            ),
            [
                "implicitCJS -> ?call",
                "run -> call @ only.ts"
            ]
        )
    }

    func testFactoryUsesTheBindingInsideItsOwnLexicalScope() throws {
        let report = try analyzeMembers([
            ("lib.js", .javascript, "", """
            function foo() { return "outer"; }
            (function (f) { if (typeof exports === 'object') module.exports = f(); })
            (function () { function foo() { return "inner"; } return {foo}; });
            """),
            ("use.js", .javascript, "", """
            const m = require('./lib');
            export function run() { return m.foo(); }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["hit", "save", "charge", "foo", "run"],
                includeLine: true
            ),
            [
                "run -> foo @ lib.js:3"
            ]
        )
    }

    func testFactoryRebindingSuppressesTheOriginalExportHint() throws {
        let report = try analyzeMembers([
            ("lib.js", .javascript, "", """
            function right() { return "right"; }
            function wrong() { return "wrong"; }
            (function (f) { f = () => ({foo: wrong}); if (typeof exports === 'object') module.exports = f(); })
            (function () { return {foo: right}; });
            """),
            ("use.js", .javascript, "", """
            const m = require('./lib');
            export function run() { return m.foo(); }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["foo", "right", "wrong"]
            ),
            [
                "run -> ?foo"
            ]
        )
    }

    func testAsyncFactoryExposesAPromiseSurface() throws {
        let report = try analyzeMembers([
            ("lib.js", .javascript, "", """
            function fake() { return "fake"; }
            (function (f) { if (typeof exports === 'object') module.exports = f(); })
            (async function () { return {foo: fake}; });
            """),
            ("use.js", .javascript, "", """
            const m = require('./lib');
            export function run() { return m.foo(); }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["foo", "fake"]
            ),
            [
                "run -> ?foo"
            ]
        )
    }

    func testGeneratorFactoryExposesAnIteratorSurface() throws {
        let report = try analyzeMembers([
            ("lib.js", .javascript, "", """
            function fake() { return "fake"; }
            (function (f) { if (typeof exports === 'object') module.exports = f(); })
            (function* () { return {foo: fake}; });
            """),
            ("use.js", .javascript, "", """
            const m = require('./lib');
            export function run() { return m.foo(); }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["run"],
                members: ["foo", "fake"]
            ),
            [
                "run -> ?foo"
            ]
        )
    }

    func testLaterPropertyRecoversAfterRepeatedSpreadInvalidation() throws {
        let report = try analyzeMembers([
            ("surface.js", .javascript, "", """
            function unsafe() {}
            function safe() {}
            module.exports = { first: unsafe, ...opaque, second: unsafe, ...opaque, last: safe };
            """),
            ("use.js", .javascript, "", """
            const names = require('./surface');
            function first() { names.first(); }
            function second() { names.second(); }
            function last() { names.last(); }
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(
                report,
                callers: ["first", "second", "last"],
                members: ["first", "second", "last", "unsafe", "safe"]
            ),
            [
                "first -> ?first",
                "last -> safe @ surface.js",
                "second -> ?second"
            ]
        )
    }

    func testProtocolRequirementDoesNotWinADistinctOverload() throws {
        let report = try analyzeMembers([
            ("use.swift", .swift, "", """
            protocol P { func hit(_ n: Int) }
            extension P { func hit(_ s: String) {} }
            func run(_ p: any P) { p.hit("x") }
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

func pr53Edges(
    _ report: RevisionFlowDeltaReport, callers: Set<String>, members: Set<String>, includeLine: Bool = false
) throws -> [String] {
    let graph = try XCTUnwrap(report.callGraph)
    let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
    return graph.edges.compactMap { edge -> String? in
        guard let caller = nodes[edge.caller], let callee = nodes[edge.callee] else { return nil }
        let origin = caller.name.components(separatedBy: "(")[0]
        let name = callee.name.components(separatedBy: "(")[0]
        guard callers.contains(origin), let member = name.split(separator: ".").last,
              members.contains(String(member))
        else { return nil }
        if callee.external {
            return "\(origin) -> ?\(name)"
        }
        let location = includeLine ? ":\((callee.range?.start.line ?? -1) + 1)" : ""
        return "\(origin) -> \(name) @ \(callee.path ?? "?")\(location)"
    }.sorted()
}
