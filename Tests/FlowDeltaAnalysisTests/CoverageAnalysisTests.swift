import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Coverage from an lcov tracefile and a Go coverprofile lands on the nodes `FlowDeltaAnalyzer` reports as changed.
final class CoverageAnalysisTests: XCTestCase {
    private struct InlineCoverage: CoverageProviding {
        let texts: [String]

        func coverage(for _: [String]) throws -> CoverageData {
            try texts.reduce(CoverageData(files: [])) { try $0.merging(CoverageFormat.parse(detecting: $1)) }
        }
    }

    private let swiftOld = """
    func total(_ values: [Int]) -> Int {
        var sum = 0
        for value in values {
            sum += value
        }
        return sum
    }
    """

    /// The tests only pass values up to 10, so the doubling branch never runs.
    private let swiftNew = """
    func total(_ values: [Int]) -> Int {
        var sum = 0
        for value in values {
            if value > 10 {
                sum += value * 2
            } else {
                sum += value
            }
        }
        return sum
    }
    """

    private let lcov = """
    TN:
    SF:/Users/ci/checkout/Sources/Calc/Total.swift
    DA:1,1
    DA:2,1
    DA:3,4
    DA:4,3
    DA:5,0
    DA:6,3
    DA:7,3
    DA:8,3
    DA:9,3
    DA:10,1
    DA:11,1
    LF:11
    LH:10
    end_of_record
    """

    private let goOld = "package calc\n\nfunc Clamp(x int) int {\n\treturn x\n}\n"
    /// The tests only call `Clamp(5)`, so the clamping block never runs.
    private let goNew = "package calc\n\nfunc Clamp(x int) int {\n\tif x > 100 {\n\t\treturn 100\n\t}\n\treturn x\n}\n"
    private let coverprofile = """
    mode: set
    example.com/widget/calc/clamp.go:3.23,4.13 1 1
    example.com/widget/calc/clamp.go:4.13,6.3 1 0
    example.com/widget/calc/clamp.go:7.2,7.10 1 1
    """

    private func analyze() throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        func file(_ path: String, _ language: SourceLanguage, _ old: String, _ new: String) -> FileComparison {
            FileComparison(
                old: SourceSnapshot(path: path, revision: base, language: language, text: old),
                new: SourceSnapshot(path: path, revision: target, language: language, text: new)
            )
        }
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [
            file("Sources/Calc/Total.swift", .swift, swiftOld, swiftNew),
            file("calc/clamp.go", .go, goOld, goNew)
        ]))
    }

    func testUntestedChangesComeFromTheAnalyzedTargetNodes() throws {
        let report = try analyze()
        let coverage = try FlowCoverageReport(
            report: report,
            provider: InlineCoverage(texts: [lcov, coverprofile]),
            options: FlowCoverageOptions(root: "example.com/widget")
        )
        XCTAssertEqual(coverage.files, [
            CoveragePathMatch(
                path: "Sources/Calc/Total.swift",
                coveragePaths: ["/Users/ci/checkout/Sources/Calc/Total.swift"],
                kind: .suffix
            ),
            CoveragePathMatch(path: "calc/clamp.go", coveragePaths: ["example.com/widget/calc/clamp.go"], kind: .root)
        ])
        XCTAssertEqual(coverage.diagnostics, [])
        XCTAssertEqual(coverage.count(of: .unknown), 0)

        let statuses = Dictionary(
            coverage.functions.flatMap(\.nodes).map { ($0.label, $0.status) },
            uniquingKeysWith: { first, _ in first }
        )
        // The `if` spans its branches in the Swift graph; only its own lines count, and they all ran.
        XCTAssertEqual(statuses["if value > 10"], .covered)
        XCTAssertEqual(statuses["sum += value * 2"], .uncovered)
        // Go's `if` line starts the clamping block, which never ran.
        XCTAssertEqual(statuses["if x > 100"], .partiallyCovered)
        XCTAssertEqual(statuses["return 100"], .uncovered)
        for node in coverage.functions.flatMap(\.nodes) where node.label == "after for" {
            XCTAssertEqual(node.status, .notApplicable)
        }

        XCTAssertEqual(coverage.untestedChanges.map(\.node.label), ["sum += value * 2", "if x > 100", "return 100"])
        XCTAssertEqual(coverage.untestedChanges.map(\.line), [4, 3, 4])
        XCTAssertEqual(
            coverage.untestedChanges.map(\.functionName),
            ["total(_ values: [Int])", "Clamp(x int)", "Clamp(x int)"]
        )
        let nodeIDs = Set(report.functionDeltas.flatMap(\.nodes).map(\.id))
        XCTAssertTrue(coverage.untestedChanges.allSatisfy { nodeIDs.contains($0.node.id) })
    }

    func testTracefilesThatSpellOneFileDifferentlyMerge() throws {
        // A second run, written with a relative path, covers the doubling branch the first run missed.
        let second = "SF:./Sources/Calc/Total.swift\nDA:4,1\nDA:5,2\nDA:6,1\nend_of_record\n"
        let coverage = try FlowCoverageReport(
            report: analyze(),
            provider: InlineCoverage(texts: [lcov, second]),
            options: FlowCoverageOptions(root: "/Users/ci/checkout")
        )
        XCTAssertEqual(coverage.files.map(\.coveragePaths), [[
            "./Sources/Calc/Total.swift",
            "/Users/ci/checkout/Sources/Calc/Total.swift"
        ]])
        XCTAssertEqual(coverage.diagnostics.map(\.path), ["calc/clamp.go"])
        let statuses = Dictionary(
            coverage.functions.flatMap(\.nodes).map { ($0.label, $0.status) },
            uniquingKeysWith: { first, _ in first }
        )
        XCTAssertEqual(statuses["sum += value * 2"], .covered)
        XCTAssertFalse(coverage.untestedChanges.contains { $0.path == "Sources/Calc/Total.swift" })
    }

    func testStaleAndMissingCoverageLeaveChangesUnknown() throws {
        let report = try analyze()
        let stale = "SF:Sources/Calc/Total.swift\nDA:5,0\nDA:90,1\nend_of_record\n"
        let coverage = try FlowCoverageReport(report: report, provider: InlineCoverage(texts: [stale]))
        XCTAssertEqual(coverage.diagnostics.map(\.code), [.staleFile, .unmatchedFile])
        XCTAssertEqual(coverage.diagnostics.map(\.path), ["Sources/Calc/Total.swift", "calc/clamp.go"])
        XCTAssertEqual(coverage.untestedChanges, [])
        XCTAssertEqual(coverage.count(of: .unknown), coverage.changedNodeCount)
    }
}
