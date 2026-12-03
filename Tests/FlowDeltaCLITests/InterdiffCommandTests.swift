@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class InterdiffCommandTests: XCTestCase {
    func testTwoRangesCompareTheIterationsInEveryFormat() throws {
        let fixture = try iterationsFixture()
        let json = fixture.run(["interdiff", "--format", "json", "main..v1", "main..v2"])
        XCTAssertEqual(json.status, 0, json.error)
        let interdiff = try decode(FlowInterdiff.self, from: json.output)
        XCTAssertEqual(interdiff.previous.target.value, try fixture.objectID("v1"))
        XCTAssertEqual(interdiff.current.target.value, try fixture.objectID("v2"))
        XCTAssertEqual(
            interdiff.rows.map { "\($0.marker.symbol) \($0.qualifiedName)" },
            ["! Shop.label()", "> Shop.price()", "< Shop.size()"]
        )
        XCTAssertEqual(interdiff.unchangedCount, 1)

        let text = fixture.run(["interdiff", "main..v1", "main..v2"])
        XCTAssertEqual(text.status, 0, text.error)
        XCTAssertEqual(text.output, InterdiffRenderer().text(interdiff))
        XCTAssertEqual(text.error, "")

        let markdown = fixture.run(["interdiff", "--format", "markdown", "main..v1", "main...v2"])
        XCTAssertEqual(markdown.status, 0, markdown.error)
        XCTAssertEqual(markdown.output, InterdiffRenderer().markdown(interdiff))
    }

    func testAllListsTheFunctionsBothIterationsChangeAlike() throws {
        let fixture = try iterationsFixture()
        let result = fixture.run(["interdiff", "--all", "--format", "json", "--jobs", "1", "main..v1", "main..v2"])
        XCTAssertEqual(result.status, 0, result.error)
        let interdiff = try decode(FlowInterdiff.self, from: result.output)
        XCTAssertEqual(interdiff.rows.filter { $0.marker == .same }.map(\.qualifiedName), ["Shop.total()"])
        XCTAssertEqual(interdiff.omittedUnchangedCount, 0)
    }

    func testSavedReportsCompareWithoutGit() throws {
        let fixture = try iterationsFixture()
        let previous = try fixture.saveReport(["main..v1"], as: "v1.json")
        let current = try fixture.saveReport(["main..v2"], as: "v2.json")
        let ranges = fixture.run(["interdiff", "--format", "json", "--all", "main..v1", "main..v2"])

        let saved = try runWithoutGit(
            ["interdiff", "--from-report", previous, "--to-report", current, "--format", "json", "--all"],
            in: temporaryDirectory()
        )
        XCTAssertEqual(saved.status, 0, saved.error)
        XCTAssertEqual(saved.output, ranges.output)
    }

    func testAFailedAnalysisOfEitherIterationExitsWith1() throws {
        let fixture = try iterationsFixture()
        try fixture.git("checkout", "-q", "-b", "v3", "v2")
        try fixture.write(unanalyzableSwiftFile, to: "Big.swift")
        try fixture.commit("v3")

        let ranges = fixture.run(["interdiff", "--format", "json", "main..v1", "main..v3"])
        XCTAssertEqual(ranges.status, 1, ranges.error)
        XCTAssertTrue(
            ranges.error.hasPrefix("Analysis failed in Big.swift: New iteration: Could not analyze Big.swift: "),
            ranges.error
        )
        let interdiff = try decode(FlowInterdiff.self, from: ranges.output)
        XCTAssertEqual(interdiff.diagnostics.filter { $0.severity == .error }.map(\.path), ["Big.swift"])

        let healthy = fixture.run(["analyze", "--format", "json", "-o", "v1.json", "main..v1"])
        XCTAssertEqual(healthy.status, 0, healthy.error)
        let failed = fixture.run(["analyze", "--format", "json", "-o", "v3.json", "main..v3"])
        XCTAssertEqual(failed.status, 1, failed.error)
        let saved = try runWithoutGit(
            [
                "interdiff", "--from-report", fixture.directory.appending(path: "v3.json").path,
                "--to-report", fixture.directory.appending(path: "v1.json").path
            ],
            in: temporaryDirectory()
        )
        XCTAssertEqual(saved.status, 1, saved.error)
        XCTAssertTrue(
            saved.error.hasPrefix("Analysis failed in Big.swift: Previous iteration: Could not analyze Big.swift: "),
            saved.error
        )
        XCTAssertTrue(saved.output.contains("Big.swift"), saved.output)
    }

    func testAnUnknownRevisionIsAnErrorAndBadArgumentsAreUsageErrors() throws {
        let fixture = try iterationsFixture()
        let unknown = fixture.run(["interdiff", "main..v1", "main..missing"])
        XCTAssertEqual(unknown.status, 1)
        XCTAssertTrue(unknown.error.hasPrefix("Error: "), unknown.error)

        let missingReport = try runWithoutGit(
            ["interdiff", "--from-report", "a.json", "--to-report", "b.json"],
            in: temporaryDirectory()
        )
        XCTAssertEqual(missingReport.status, 1)
        XCTAssertTrue(missingReport.error.hasPrefix("Error: Could not read the report a.json: "), missingReport.error)

        let directory = try temporaryDirectory()
        for arguments in [
            ["interdiff"],
            ["interdiff", "main..v1"],
            ["interdiff", "main..v1", "main..v2", "main..v3"],
            ["interdiff", "main", "v1"],
            ["interdiff", "main..v1", "v2"],
            ["interdiff", "--from-report", "a.json", "main..v1", "main..v2"],
            ["interdiff", "--from-report", "a.json"],
            ["interdiff", "--to-report", "b.json", "main..v1", "main..v2"],
            ["interdiff", "--format", "table", "main..v1", "main..v2"]
        ] {
            let result = runWithoutGit(arguments, in: directory)
            XCTAssertEqual(result.status, 64, "\(arguments): \(result.error)")
            XCTAssertEqual(result.output, "", "\(arguments)")
        }
    }

    /// A repository with `main` and two iterations of a branch off it. Both add an early return to `total()`; they
    /// change `label()` differently; only `v1` changes `size()` and only `v2` changes `price()`.
    private func iterationsFixture() throws -> GitFixture {
        let fixture = try temporaryGitFixture()
        try fixture.git("checkout", "-q", "-b", "main")
        try fixture.write(Self.shop(), to: "Shop.swift")
        try fixture.commit("base")
        let guarded = "        if items.isEmpty {\n            return 0\n        }\n"
        let iterations = [
            "v1": Self.shop(guardLines: guarded, label: "one", size: "items.count + 1"),
            "v2": Self.shop(guardLines: guarded, label: "two", price: "2")
        ]
        for (name, text) in iterations.sorted(by: { $0.key < $1.key }) {
            try fixture.git("checkout", "-q", "-b", name, "main")
            try fixture.write(text, to: "Shop.swift")
            try fixture.commit(name)
        }
        return fixture
    }

    private static func shop(
        guardLines: String = "",
        label: String = "shop",
        size: String = "items.count",
        price: String = "1"
    ) -> String {
        """
        struct Shop {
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

            func size() -> Int {
                return \(size)
            }

            func price() -> Int {
                return \(price)
            }
        }

        """
    }
}
