@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class AnalyzeFeatureTests: XCTestCase {
    func testWithoutFeatureOptionsOutputHasNoAppendices() throws {
        let fixture = try cartFixture()
        let report = try fixture.report(["HEAD~1"])
        let table = fixture.run(["HEAD~1"])
        XCTAssertEqual(table.status, 0, table.error)
        XCTAssertEqual(table.output, try FlowDeltaReportExporter().render(report, format: .table))
        let markdown = fixture.run(["--format", "markdown", "HEAD~1"])
        XCTAssertEqual(markdown.status, 0, markdown.error)
        XCTAssertEqual(markdown.output, try FlowDeltaReportExporter().render(report, format: .markdown))
        let json = fixture.run(["--format", "json", "HEAD~1"])
        let document = try decode(FlowDeltaJSONDocument.self, from: json.output)
        XCTAssertNil(document.appendices)
        XCTAssertFalse(json.output.contains("\"appendices\""))
    }

    func testPathsAppendsTheNoiseFilteredPathDeltaToEveryFormatThatHoldsAppendices() throws {
        let fixture = try cartFixture()
        let report = try fixture.report(["HEAD~1"])
        let paths = FlowPathDeltaReport(report: FlowNoiseFilter.apply(.hideCosmetic, to: report))
        XCTAssertGreaterThan(paths.count(of: .added), 0)

        let table = fixture.run(["--paths", "--noise", "hide-cosmetic", "HEAD~1"])
        XCTAssertEqual(table.status, 0, table.error)
        XCTAssertTrue(table.output.hasSuffix("\nPaths\n-----\n" + PathDeltaRenderer().text(paths)), table.output)

        let markdown = fixture.run(["--paths", "--noise", "hide-cosmetic", "--format", "markdown", "HEAD~1"])
        XCTAssertEqual(markdown.status, 0, markdown.error)
        let body = PathDeltaRenderer().markdown(paths).replacingOccurrences(of: "## Path changes\n\n", with: "")
        XCTAssertTrue(markdown.output.hasSuffix("\n## Paths\n\n" + body), markdown.output)

        let json = fixture.run(["--paths", "--noise", "hide-cosmetic", "--format", "json", "HEAD~1"])
        XCTAssertEqual(json.status, 0, json.error)
        let document = try decode(FlowDeltaJSONDocument.self, from: json.output)
        XCTAssertEqual(try document.appendices?["paths"]?.decode(FlowPathDeltaReport.self), paths)
        XCTAssertNil(document.appendices?["coverage"])
    }

    func testCoverageAppendsUntestedChangesFromAnLCOVFile() throws {
        let fixture = try cartFixture()
        try fixture.write(Self.lcov(path: "Cart.swift"), to: "coverage/lcov.info")
        let report = try fixture.report(["HEAD~1"])
        let data = try CoverageFormat.lcov.parse(Self.lcov(path: "Cart.swift"))
        let coverage = FlowCoverageReport(report: report, coverage: data)
        XCTAssertGreaterThan(coverage.untestedChanges.count, 0)
        XCTAssertLessThan(coverage.untestedChanges.count, coverage.changedNodeCount)

        let table = fixture.run(["--coverage", "coverage/lcov.info", "HEAD~1"])
        XCTAssertEqual(table.status, 0, table.error)
        XCTAssertTrue(
            table.output.hasSuffix("\nCoverage\n--------\n" + CoverageGapRenderer().text(coverage)),
            table.output
        )
        XCTAssertTrue(table.output.contains("Untested changes: "), table.output)

        let markdown = fixture.run(["--coverage", "coverage/lcov.info", "--format", "markdown", "--paths", "HEAD~1"])
        XCTAssertEqual(markdown.status, 0, markdown.error)
        let body = CoverageGapRenderer().markdown(coverage).replacingOccurrences(
            of: "## Untested changes\n\n",
            with: ""
        )
        XCTAssertTrue(markdown.output.hasSuffix("\n## Coverage\n\n" + body), markdown.output)
        XCTAssertTrue(markdown.output.contains("\n## Paths\n\n"), markdown.output)

        let json = fixture.run(
            ["--coverage", "coverage/lcov.info", "--coverage-format", "lcov", "--format", "json", "HEAD~1"]
        )
        XCTAssertEqual(json.status, 0, json.error)
        let document = try decode(FlowDeltaJSONDocument.self, from: json.output)
        XCTAssertEqual(try document.appendices?["coverage"]?.decode(FlowCoverageReport.self), coverage)
    }

    func testCoverageRootReadsAbsoluteCoveragePathsAndSavedReportsNeedNoGit() throws {
        let fixture = try cartFixture()
        let saved = try fixture.saveReport(["HEAD~1"], as: "report.json")
        let elsewhere = try temporaryDirectory()
        try Self.lcov(path: "/build/checkout/Cart.swift").write(
            to: elsewhere.appending(path: "lcov.info"),
            atomically: true,
            encoding: .utf8
        )
        let unresolved = runWithoutGit(["--report", saved, "--coverage", "lcov.info"], in: elsewhere)
        XCTAssertEqual(unresolved.status, 0, unresolved.error)
        XCTAssertTrue(unresolved.output.contains("Coverage unknown for "), unresolved.output)

        let rooted = runWithoutGit(
            ["--report", saved, "--coverage", "lcov.info", "--coverage-root", "/build/checkout", "--format", "json"],
            in: elsewhere
        )
        XCTAssertEqual(rooted.status, 0, rooted.error)
        let document = try decode(FlowDeltaJSONDocument.self, from: rooted.output)
        let coverage = try XCTUnwrap(document.appendices?["coverage"]?.decode(FlowCoverageReport.self))
        XCTAssertEqual(coverage.files.map(\.path), ["Cart.swift"])
        XCTAssertEqual(coverage.count(of: .unknown), 0)
        XCTAssertGreaterThan(coverage.untestedChanges.count, 0)
    }

    func testUnreadableCoverageExitsWith1AndBadOptionsWith64() throws {
        let directory = try temporaryDirectory()
        let fixture = try cartFixture()
        let saved = try fixture.saveReport(["HEAD~1"], as: "report.json")
        try "SF:Cart.swift\nDA:x\nend_of_record\n".write(
            to: directory.appending(path: "bad.info"),
            atomically: true,
            encoding: .utf8
        )
        let missing = runWithoutGit(["--report", saved, "--coverage", "missing.info"], in: directory)
        XCTAssertEqual(missing.status, 1)
        XCTAssertTrue(missing.error.hasPrefix("Error: Could not read the coverage file missing.info: "), missing.error)
        XCTAssertEqual(missing.output, "")

        let malformed = runWithoutGit(["--report", saved, "--coverage", "bad.info"], in: directory)
        XCTAssertEqual(malformed.status, 1)
        XCTAssertEqual(
            malformed.error,
            "Error: Could not read the coverage file bad.info: 2: malformed record: DA:x\n"
        )

        for arguments in [
            ["--coverage-format", "lcov", "HEAD~1"],
            ["--coverage-root", "/build", "HEAD~1"],
            ["--coverage", "lcov.info", "--coverage-format", "cobertura", "HEAD~1"]
        ] {
            let result = runWithoutGit(arguments, in: directory)
            XCTAssertEqual(result.status, 64, "\(arguments): \(result.error)")
        }
    }

    /// lcov 1.16 keeps a CRLF line's carriage return in its checksum and lcov 2 leaves it out. Each trace of the
    /// unchanged target is fresh, and repeated `--coverage` merges them into coverage that is fresh too.
    func testFreshTracesOfACRLFFileByTwoLCOVVersionsStayFreshMerged() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write("func value() -> Int {\r\n    1\r\n}\r\n", to: "Value.swift")
        try fixture.commit("base")
        try fixture.write("func value() -> Int {\r\n    2\r\n}\r\n", to: "Value.swift")
        try fixture.commit("target")
        // Perl's `md5_base64` of each target line with its carriage return, then without it.
        let checksums = [
            ["wn5Wljjkm/vRrClU7edoqw", "jQaqp4G/047Fac307jUw8g", "sWonit7p/T7068Zsq98OQw"],
            ["HnNybOxEILQKtUDeuZyCyA", "qDyloYwrbB/jgWnS5jl+lA", "y7GE3Y4FyXCeXcrtqgSVzw"]
        ]
        for (name, lines) in zip(["lcov-1.16.info", "lcov-2.info"], checksums) {
            let records = lines.enumerated().map { "DA:\($0.offset + 1),1,\($0.element)" }
            try fixture.write((["SF:Value.swift"] + records + ["end_of_record", ""]).joined(separator: "\n"), to: name)
        }

        for files in [["lcov-1.16.info"], ["lcov-2.info"], ["lcov-1.16.info", "lcov-2.info"]] {
            let result = fixture.run(files.flatMap { ["--coverage", $0] } + ["--format", "json", "HEAD~1"])
            XCTAssertEqual(result.status, 0, result.error)
            let document = try decode(FlowDeltaJSONDocument.self, from: result.output)
            let coverage = try XCTUnwrap(document.appendices?["coverage"]?.decode(FlowCoverageReport.self))
            XCTAssertEqual(coverage.diagnostics, [], "\(files)")
            XCTAssertEqual(coverage.count(of: .unknown), 0, "\(files)")
            XCTAssertGreaterThan(coverage.changedNodeCount, 0, "\(files)")
        }
    }

    func testAppendicesNameTheirSectionsAndDropTheRenderersHeadings() throws {
        let revision = RevisionIdentity("abc")
        let paths = PathDeltaAppendix(FlowPathDeltaReport(base: revision, target: revision, functions: []))
        XCTAssertEqual([paths.key, paths.title], ["paths", "Paths"])
        XCTAssertEqual(paths.text(), PathDeltaRenderer().text(paths.report))
        XCTAssertTrue(paths.markdown().hasPrefix("Revisions `abc..abc`."), paths.markdown())

        let coverage = CoverageAppendix(FlowCoverageReport(base: revision, target: revision, functions: []))
        XCTAssertEqual([coverage.key, coverage.title], ["coverage", "Coverage"])
        XCTAssertEqual(coverage.text(), "Untested changes: 0 of 0 changed nodes\n")
        XCTAssertEqual(coverage.markdown(), "Untested changes: 0 of 0 changed nodes.\n")
        XCTAssertEqual(try coverage.json().decode(FlowCoverageReport.self), coverage.report)
    }

    /// A repository whose last commit adds an early return to `Cart.total()` and changes `Cart.label()`.
    private func cartFixture() throws -> GitFixture {
        let fixture = try temporaryGitFixture()
        try fixture.write(Self.cart(guardLines: "", label: "cart"), to: "Cart.swift")
        try fixture.commit("base")
        try fixture.write(Self.cart(
            guardLines: "        if items.isEmpty {\n            return 0\n        }\n",
            label: "basket"
        ), to: "Cart.swift")
        try fixture.commit("target")
        return fixture
    }

    private static func cart(guardLines: String, label: String) -> String {
        """
        struct Cart {
            var items: [Int]

            func total() -> Int {
        \(guardLines)        var sum = 0
                for item in items {
                    sum += item
                }
                return sum
            }

            func label() -> String {
                return "\(label)"
            }
        }

        """
    }

    /// An lcov record for the target `Cart.swift` at `path`: the early return never ran, everything else did.
    private static func lcov(path: String) -> String {
        let hits = [5: 3, 6: 0, 8: 3, 9: 3, 10: 5, 12: 3, 16: 1]
        let lines = hits.sorted { $0.key < $1.key }.map { "DA:\($0.key),\($0.value)" }
        return (["TN:", "SF:\(path)"] + lines + ["end_of_record", ""]).joined(separator: "\n")
    }
}
