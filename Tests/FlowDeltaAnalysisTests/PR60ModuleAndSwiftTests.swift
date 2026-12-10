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
