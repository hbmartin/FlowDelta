@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class ConflictsCommandTests: XCTestCase {
    func testBranchesChangingOneFunctionGetFindingsInEveryFormat() throws {
        let fixture = try branchesFixture()
        let json = fixture.run(["conflicts", "--format", "json", "a", "b"])
        XCTAssertEqual(json.status, 0, json.error)
        let preview = try decode(FlowConflictPreview.self, from: json.output)
        XCTAssertEqual(preview.base.value, try fixture.objectID("main"))
        XCTAssertEqual(preview.left.value, try fixture.objectID("a"))
        XCTAssertEqual(preview.right.value, try fixture.objectID("b"))
        XCTAssertTrue(preview.findings.contains { $0.kind == .sameStatement }, json.output)
        XCTAssertTrue(preview.findings.contains { $0.kind == .dataConfluence }, json.output)

        let text = fixture.run(["conflicts", "a", "b"])
        XCTAssertEqual(text.status, 0, text.error)
        XCTAssertEqual(text.output, ConflictPreviewRenderer().text(preview))
        XCTAssertEqual(text.error, "")

        let markdown = fixture.run(["conflicts", "--format", "markdown", "-o", "preview.md", "a", "b"])
        XCTAssertEqual(markdown.status, 0, markdown.error)
        XCTAssertEqual(markdown.output, "")
        XCTAssertEqual(
            try String(contentsOf: fixture.directory.appending(path: "preview.md"), encoding: .utf8),
            ConflictPreviewRenderer().markdown(preview)
        )
    }

    func testExitCodeExitsWith2OnlyWhenThereAreFindings() throws {
        let fixture = try branchesFixture()
        let found = fixture.run(["conflicts", "--exit-code", "a", "b"])
        XCTAssertEqual(found.status, 2, found.error)
        XCTAssertEqual(found.output, fixture.run(["conflicts", "a", "b"]).output)
        XCTAssertEqual(found.error, "")

        let omitted = fixture.run(["conflicts", "--exit-code", "--max-findings", "0", "--format", "json", "a", "b"])
        XCTAssertEqual(omitted.status, 2, omitted.error)
        let preview = try decode(FlowConflictPreview.self, from: omitted.output)
        XCTAssertEqual(preview.findings, [])
        XCTAssertGreaterThan(preview.omittedCount, 0)

        let apart = fixture.run(["conflicts", "--exit-code", "--format", "json", "a", "c"])
        XCTAssertEqual(apart.status, 0, apart.error)
        XCTAssertEqual(try decode(FlowConflictPreview.self, from: apart.output).findings, [])
    }

    func testBaseComparesBothBranchesWithTheGivenRevision() throws {
        let fixture = try branchesFixture()
        let implied = fixture.run(["conflicts", "--format", "json", "a", "b"])
        let given = fixture.run(["conflicts", "--base", "main", "--format", "json", "-C", ".", "a", "b"])
        XCTAssertEqual(given.status, 0, given.error)
        XCTAssertEqual(given.output, implied.output)
    }

    func testAFailedAnalysisExitsWith1EvenWithExitCode() throws {
        let fixture = try branchesFixture()
        try fixture.git("checkout", "-q", "-b", "big", "main")
        let doubled = Self.base.replacingOccurrences(of: "return total", with: "return total * 2")
        try fixture.write(doubled, to: "Cart.swift")
        try fixture.write(unanalyzableSwiftFile, to: "Big.swift")
        try fixture.commit("big")

        let result = fixture.run(["conflicts", "--exit-code", "--format", "json", "a", "big"])
        XCTAssertEqual(result.status, 1, result.error)
        XCTAssertTrue(
            result.error.hasPrefix("Analysis failed in Big.swift: Right branch: Could not analyze Big.swift: "),
            result.error
        )
        let preview = try decode(FlowConflictPreview.self, from: result.output)
        XCTAssertFalse(preview.findings.isEmpty)
        // The error, then the warning that the overlap in the file is unknown.
        XCTAssertEqual(preview.diagnostics?.map(\.path), ["Big.swift", "Big.swift"])
        XCTAssertEqual(preview.diagnostics?.map(\.severity), [.error, .warning])

        let healthy = fixture.run(["conflicts", "--format", "json", "a", "b"])
        XCTAssertNil(try decode(FlowConflictPreview.self, from: healthy.output).diagnostics)
        XCTAssertFalse(healthy.output.contains("\"diagnostics\""))
    }

    func testAnUnknownBranchIsAnErrorAndBadArgumentsAreUsageErrors() throws {
        let fixture = try branchesFixture()
        let unknown = fixture.run(["conflicts", "a", "missing"])
        XCTAssertEqual(unknown.status, 1)
        XCTAssertTrue(unknown.error.hasPrefix("Error: "), unknown.error)
        XCTAssertEqual(unknown.output, "")

        let directory = try temporaryDirectory()
        for arguments in [
            ["conflicts"],
            ["conflicts", "a"],
            ["conflicts", "a", "b", "c"],
            ["conflicts", "--max-findings", "-1", "a", "b"],
            ["conflicts", "--base", "", "a", "b"],
            ["conflicts", "--format", "table", "a", "b"]
        ] {
            let result = runWithoutGit(arguments, in: directory)
            XCTAssertEqual(result.status, 64, "\(arguments): \(result.error)")
            XCTAssertEqual(result.output, "", "\(arguments)")
        }
    }

    /// A repository whose `main` has `Cart.swift`, with branches `a`, `b` and `c` off it: `a` and `b` change
    /// `shippingTotal(rate:)`, and `c` changes only `label()`.
    private func branchesFixture() throws -> GitFixture {
        let fixture = try temporaryGitFixture()
        try fixture.git("checkout", "-q", "-b", "main")
        try fixture.write(Self.base, to: "Cart.swift")
        try fixture.commit("base")
        let branches = [
            "a": [("item.price * rate", "item.price * rate + 1"), ("return total", "return total + 1")],
            "b": [("total += price", "total += price + 2"), ("return total", "return total - 1")],
            "c": [("\"cart\"", "\"basket\"")]
        ]
        for (name, edits) in branches.sorted(by: { $0.key < $1.key }) {
            try fixture.git("checkout", "-q", "-b", name, "main")
            try fixture.write(
                edits.reduce(Self.base) { $0.replacingOccurrences(of: $1.0, with: $1.1) },
                to: "Cart.swift"
            )
            try fixture.commit(name)
        }
        try fixture.git("checkout", "-q", "main")
        return fixture
    }

    private static let base = """
    struct Cart {
        var items: [Item]

        func shippingTotal(rate: Int) -> Int {
            var total = 0
            for item in items {
                let price = item.price * rate
                total += price
            }
            return total
        }

        func label() -> String {
            let name = "cart"
            return name
        }
    }

    """
}
