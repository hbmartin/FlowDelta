@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class PR60ModuleAndSwiftTests: XCTestCase {
    // MARK: Script modules

    func testRootAliasWithoutSourceDirectorySearchesEachAncestor() throws {
        let library: MemberSource = ("lib/db.ts", .typescript, "", "export function query() {}")
        let page: MemberSource = ("app/dashboard/page.tsx", .typescript, "", """
        import { query } from '@/lib/db';
        export function Page() { query(); }
        """)
        let report = try analyzeMembers([library, page])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["Page"], members: ["query"]),
            ["Page -> query @ lib/db.ts"]
        )
        let decoy: MemberSource = ("app/dashboard/lib/db.ts", .typescript, "", "export function query() {}")
        let ambiguous = try analyzeMembers([library, decoy, page])
        XCTAssertEqual(try pr53Edges(ambiguous, callers: ["Page"], members: ["query"]), ["Page -> ?query"])
    }

    func testRequireMapsAnExplicitJavaScriptExtensionToItsTypeScriptSource() throws {
        let report = try analyzeMembers([
            ("foo.ts", .typescript, "", "export function run() {}"),
            ("use.js", .javascript, "", """
            const {run} = require('./foo.js');
            export function use() { run(); }
            """)
        ])
        XCTAssertEqual(try pr53Edges(report, callers: ["use"], members: ["run"]), ["use -> run @ foo.ts"])

        let both = try analyzeMembers([
            ("foo.ts", .typescript, "", "export function run() {}"),
            ("foo.js", .javascript, "", "function run() {} module.exports = {run};"),
            ("use.js", .javascript, "", """
            const {run} = require('./foo.js');
            export function use() { run(); }
            """)
        ])
        XCTAssertEqual(try pr53Edges(both, callers: ["use"], members: ["run"]), ["use -> run @ foo.js"])
    }

    func testRequirePrefersTheFileStemBeforeItsIndex() throws {
        let report = try analyzeMembers([
            ("lib.ts", .typescript, "", "export function run() {}"),
            ("lib/index.js", .javascript, "", "function run() {} module.exports = {run};"),
            ("use.js", .javascript, "", """
            const {run} = require('./lib');
            export function use() { run(); }
            """)
        ])
        XCTAssertEqual(try pr53Edges(report, callers: ["use"], members: ["run"]), ["use -> run @ lib.ts"])
    }

    func testRequireThroughARootAliasSearchesEachCandidatePath() throws {
        let library: MemberSource = ("lib/db.js", .javascript, "", "function run() {} module.exports = {run};")
        let user: MemberSource = ("app/dashboard/page.js", .javascript, "", """
        const {run} = require('@/lib/db');
        export function use() { run(); }
        """)
        let report = try analyzeMembers([library, user])
        XCTAssertEqual(try pr53Edges(report, callers: ["use"], members: ["run"]), ["use -> run @ lib/db.js"])
        let decoy: MemberSource = ("app/lib/db.ts", .typescript, "", "export function run() {}")
        let ambiguous = try analyzeMembers([library, decoy, user])
        XCTAssertEqual(try pr53Edges(ambiguous, callers: ["use"], members: ["run"]), ["use -> ?run"])
    }

    func testRootAliasCandidatesMatchFilesFromEveryAncestor() {
        let files = ["lib/db.ts", "app/lib/db.ts", "app/dashboard/lib/db/index.ts", "other/lib/db.ts"]
        XCTAssertEqual(
            files.filter {
                MemberImports.module("@/lib/db", importedBy: "app/dashboard/page.tsx", is: $0, family: .script)
            },
            ["lib/db.ts", "app/lib/db.ts", "app/dashboard/lib/db/index.ts"]
        )
        XCTAssertEqual(
            files.filter { MemberImports.module("@/lib/db", importedBy: "src/page.tsx", is: $0, family: .script) },
            []
        )
    }
}
