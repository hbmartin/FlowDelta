@testable import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaParse
import Synchronization
import XCTest

final class ConcernTypeScopeTests: XCTestCase {
    func testSwiftAndGoGenericScopesKeepExternalReferencesAndExcludeShadowedNames() throws {
        let fixtures: [(String, SourceLanguage, String)] = [
            ("scope.swift", .swift, """
            struct Item { var cost: Int }
            struct Config { var value: Int }
            struct Renderer<Item> {
                func render(_ item: Item) -> Int {
                    let copy: Item = item
                    let config: Config = load()
                    use(copy, config)
                    return 1
                }
            }
            """),
            ("scope.go", .go, """
            package p
            type Item struct { cost int }
            type Config struct { value int }
            func render[Item, Other any](item Item, other Other) int {
                var copy Item = item
                var config Config
                use(copy, config, other)
                return 1
            }
            """),
            ("receiver.go", .go, """
            package p
            type Item struct { cost int }
            type Config struct { value int }
            type Box[Element any] struct { value Element }
            func (box *Box[Item]) render() int {
                var copy Item = box.value
                var config Config
                use(copy, config)
                return 1
            }
            """),
            ("function.swift", .swift, """
            struct Item { var cost: Int }
            struct Config { var value: Int }
            func render<Item>(_ item: Item) -> Int {
                let copy: Item = item
                let config: Config = load()
                use(copy, config)
                return 1
            }
            """)
        ]
        for (path, language, before) in fixtures {
            let after = before.replacingOccurrences(
                of: language == .swift ? ": Int }" : " int }",
                with: language == .swift ? ": Int64 }" : " int64 }"
            )
            .replacingOccurrences(of: "return 1", with: "return 2")
            let report = try analyze([comparison(path, language, before, after)])
            try assertReference(to: "Config", excluding: "Item", in: report, message: path)
            XCTAssertEqual(HeuristicConcernGrouper().concerns(for: report), report.concerns, path)
        }
    }

    func testGoAliasDeclarationOnlyReferencesTheRightHandType() throws {
        let before = """
        package p
        type Local struct { cost int }
        type Config struct { value int }
        func render() int {
            type Local = Config
            return 1
        }
        """
        let after = before.replacingOccurrences(of: " int }", with: " int64 }")
            .replacingOccurrences(of: "return 1", with: "return 2")
        let report = try analyze([comparison("alias.go", .go, before, after)])
        try assertReference(to: "Config", excluding: "Local", in: report)
    }

    func testReportOnlyRegroupingKeepsValueLinksWhenTypeScopeCannotBeRecovered() throws {
        let before = """
        const LIMIT = 1;
        interface Item { amount: number }
        function render<Item>(item: Item) {
            const copy = item as Item;
            return LIMIT + 1;
        }
        """ + "\n" + String(repeating: "0;\n", count: 34000)
        let after = before.replacingOccurrences(of: "LIMIT = 1", with: "LIMIT = 2")
            .replacingOccurrences(of: "amount: number", with: "amount: string")
            .replacingOccurrences(of: "LIMIT + 1", with: "LIMIT + 2")
        let file = comparison("scope.ts", .typescript, before, after)
        let report = try analyze([file], limits: AnalysisLimits(maximumSyntaxNodesPerFile: 130_000))
        let targetSnapshot = try XCTUnwrap(file.new)
        XCTAssertThrowsError(try SourceSyntaxParser().parse(targetSnapshot)) { error in
            guard case SourceSyntaxParserError.nodeLimitExceeded = error else {
                return XCTFail("Expected the default node limit, got \(error)")
            }
        }
        try assertReference(to: "LIMIT", excluding: "Item", in: report)
        XCTAssertEqual(HeuristicConcernGrouper().concerns(for: report), report.concerns)
    }

    func testReportOnlyRegroupingSkipsUnchangedFilesAndReusesTheExactTargetScope() throws {
        let before = "interface Item { amount: number }\nfunction render() { let item: Item; return 1; }"
        let after = before.replacingOccurrences(of: "amount: number", with: "amount: string")
            .replacingOccurrences(of: "return 1", with: "return 2")
        let unchanged = "function normalize(value: number) { return value; }"
        let report = try analyze([
            comparison("scope.ts", .typescript, before, after),
            comparison("unchanged.ts", .typescript, unchanged, unchanged)
        ])
        let seen = Mutex<[String]>([])
        let grouper = HeuristicConcernGrouper(parseTarget: { snapshot in
            seen.withLock { $0.append(snapshot.path) }
            return try SourceSyntaxParser().parse(snapshot)
        })
        XCTAssertEqual(grouper.concerns(for: report), report.concerns)
        XCTAssertEqual(grouper.concerns(for: report), report.concerns)
        XCTAssertEqual(seen.withLock { $0 }, ["scope.ts"])

        let empty = RevisionFlowDeltaReport(base: report.base, target: report.target, files: report.files.filter {
            $0.path == "unchanged.ts"
        })
        XCTAssertEqual(grouper.concerns(for: empty), [])
        XCTAssertEqual(seen.withLock { $0 }, ["scope.ts"])

        let updated = try analyze([comparison("scope.ts", .typescript, before, after + "\n")])
        XCTAssertEqual(grouper.concerns(for: updated), updated.concerns)
        XCTAssertEqual(seen.withLock { $0 }, ["scope.ts", "scope.ts"])
    }

    private func assertReference(
        to name: String, excluding shadowed: String, in report: RevisionFlowDeltaReport, message: String = ""
    ) throws {
        let target = try XCTUnwrap(report.entityChanges.first { $0.new?.name == name }?.entityID)
        let excluded = try XCTUnwrap(report.entityChanges.first { $0.new?.name == shadowed }?.entityID)
        let render = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "render" }?.entityID)
        let concerns = try XCTUnwrap(report.concerns)
        XCTAssertTrue(concerns.contains { $0.memberIDs == [excluded] }, message)
        let references = concerns.flatMap(\.links).filter { $0.reason == .reference }
        XCTAssertEqual(references, [FlowConcernLink(from: render, to: target, reason: .reference)], message)
    }

    private func comparison(
        _ path: String,
        _ language: SourceLanguage,
        _ before: String,
        _ after: String
    ) -> FileComparison {
        FileComparison(
            old: SourceSnapshot(path: path, revision: RevisionIdentity("base"), language: language, text: before),
            new: SourceSnapshot(path: path, revision: RevisionIdentity("target"), language: language, text: after)
        )
    }

    private func analyze(
        _ files: [FileComparison], limits: AnalysisLimits = .default
    ) throws -> RevisionFlowDeltaReport {
        try FlowDeltaAnalyzer().analyze(
            RevisionComparison(base: RevisionIdentity("base"), target: RevisionIdentity("target"), files: files),
            limits: limits
        )
    }
}
