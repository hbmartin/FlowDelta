import ArgumentParser
@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

/// `--coverage-root` repeats, and each value is a prefix, or a prefix and the repository directory it stands for.
final class CoverageRootOptionTests: XCTestCase {
    func testValuesAreAPrefixAndARepositoryDirectory() throws {
        let cases: [(String, CoverageRoot)] = [
            ("example.com/m", CoverageRoot(prefix: "example.com/m")),
            ("", CoverageRoot(prefix: "")),
            ("example.com/tools=tools", CoverageRoot(prefix: "example.com/tools", directory: "tools")),
            ("example.com/tools=./tools/gen/", CoverageRoot(prefix: "example.com/tools", directory: "tools/gen")),
            ("/ci=a//b/./c", CoverageRoot(prefix: "/ci", directory: "a/b/c")),
            ("/ci=a\\b", CoverageRoot(prefix: "/ci", directory: "a/b")),
            ("/ci=tools/../cmd", CoverageRoot(prefix: "/ci", directory: "cmd")),
            ("/ci=tools/..", CoverageRoot(prefix: "/ci", directory: "")),
            ("/ci=.", CoverageRoot(prefix: "/ci", directory: "")),
            ("/a=b=c", CoverageRoot(prefix: "/a=b", directory: "c")),
            ("/a=b=", CoverageRoot(prefix: "/a=b", directory: ""))
        ]
        for (value, root) in cases {
            XCTAssertEqual(try CoverageOptions.root(value), root, value)
        }
    }

    func testTheOptionRepeatsInOrderAndNeedsCoverage() throws {
        let options = try CoverageOptions.parse([
            "--coverage", "a.info", "--coverage-root", "/ci", "--coverage-root", "example.com/tools=tools"
        ])
        XCTAssertEqual(options.coverageRoot, ["/ci", "example.com/tools=tools"])
        XCTAssertThrowsError(try CoverageOptions.parse(["--coverage-root", "/ci", "--coverage-root", "/ci=a"]))
    }

    func testDirectoriesOutsideTheRepositoryAreUsageErrors() throws {
        let directory = try temporaryDirectory()
        let errors = [
            "=tools": "--coverage-root =tools gives no prefix before =, such as the checkout's directory or a Go "
                + "module path.",
            "x=/abs": "--coverage-root x=/abs gives the directory /abs, which must be relative to the repository's "
                + "root.",
            "x=~/d": "--coverage-root x=~/d gives the directory ~/d, which must be relative to the repository's root.",
            "x=\\abs": "--coverage-root x=\\abs gives the directory \\abs, which must be relative to the repository's "
                + "root.",
            "x=../d": "--coverage-root x=../d gives the directory ../d, which leaves the repository.",
            "x=a/../../d": "--coverage-root x=a/../../d gives the directory a/../../d, which leaves the repository."
        ]
        for (value, message) in errors {
            XCTAssertThrowsError(try CoverageOptions.root(value), value) { error in
                XCTAssertEqual((error as? ValidationError)?.message, message)
            }
            let result = runWithoutGit(
                ["--coverage", "lcov.info", "--coverage-root", "/ci", "--coverage-root", value, "HEAD~1"],
                in: directory
            )
            XCTAssertEqual(result.status, 64, "\(value): \(result.error)")
            XCTAssertTrue(result.error.hasPrefix("Error: \(message)\n"), result.error)
            XCTAssertEqual(result.output, "", value)
        }
    }

    /// The value splits at its last `=`, so a prefix that holds `=` needs a trailing `=`, which reads as the
    /// repository's root, and the help says so.
    func testHelpTellsAPrefixHoldingAnEqualsSignToEndWithOne() throws {
        let help = FlowDeltaCommand.helpMessage(for: AnalyzeCommand.self, columns: 1000)
        XCTAssertTrue(help.contains("a prefix that holds = takes a trailing =, as in /tmp/build=/project="), help)
        XCTAssertEqual(try CoverageOptions.root("/tmp/build=/project="), CoverageRoot(prefix: "/tmp/build=/project"))
        XCTAssertThrowsError(try CoverageOptions.root("/tmp/build=/project"), "Without it, /project is a directory")
    }

    func testGoModulesInSubdirectoriesResolveUnderTheirDirectories() throws {
        let fixture = try goModulesFixture()
        try fixture.write(Self.profile, to: "cover.out")
        let rootModuleOnly = try coverage(
            fixture.run(["--coverage", "cover.out", "--coverage-root", "example.com/m", "--format", "json", "HEAD~1"])
        )
        XCTAssertEqual(rootModuleOnly.files.map(\.path), ["main.go"])
        XCTAssertEqual(rootModuleOnly.diagnostics.map(\.path), ["tools/main.go"])
        XCTAssertEqual(rootModuleOnly.diagnostics.map(\.code), [.unmatchedFile])

        let both = try coverage(fixture.run([
            "--coverage", "cover.out", "--coverage-root", "example.com/m", "--coverage-root",
            "example.com/codegen=./tools/", "--format", "json", "HEAD~1"
        ]))
        XCTAssertEqual(both.files.map(\.path), ["main.go", "tools/main.go"])
        XCTAssertEqual(both.files.map(\.kind), [.root, .root])
        XCTAssertEqual(both.files.map(\.coveragePaths), [["example.com/m/main.go"], ["example.com/codegen/main.go"]])
        XCTAssertEqual(both.diagnostics, [])
        XCTAssertEqual(both.count(of: .unknown), 0)
        XCTAssertEqual(Set(both.untestedChanges.map(\.path)), ["main.go", "tools/main.go"])
    }

    func testAPathPrefixIsMadeAbsoluteAndKeepsItsDirectory() throws {
        let fixture = try goModulesFixture()
        let saved = try fixture.saveReport(["HEAD~1"], as: "report.json")
        let elsewhere = try temporaryDirectory()
        try Self.profile.replacingOccurrences(of: "example.com/codegen/", with: "/build/gen/").write(
            to: elsewhere.appending(path: "cover.out"),
            atomically: true,
            encoding: .utf8
        )
        let result = runWithoutGit([
            "--report", saved, "--coverage", "cover.out", "--coverage-root", "/build/../build/gen/=tools",
            "--format", "json"
        ], in: elsewhere)
        let coverage = try coverage(result)
        XCTAssertEqual(coverage.files.map(\.path), ["tools/main.go"])
        XCTAssertEqual(coverage.files.first?.coveragePaths, ["/build/gen/main.go"])
        XCTAssertEqual(coverage.files.first?.kind, .root)
    }

    // MARK: Helpers

    /// The coverage appendix of a successful JSON run.
    private func coverage(_ result: CommandResult) throws -> FlowCoverageReport {
        XCTAssertEqual(result.status, 0, result.error)
        let document = try decode(FlowDeltaJSONDocument.self, from: result.output)
        return try XCTUnwrap(document.appendices?["coverage"]?.decode(FlowCoverageReport.self))
    }

    /// A repository whose root is the Go module `example.com/m` and whose `tools` directory is the module
    /// `example.com/codegen`. The last commit adds an early return to the `main.go` of each.
    private func goModulesFixture() throws -> GitFixture {
        let fixture = try temporaryGitFixture()
        try fixture.write("module example.com/m\n\ngo 1.22\n", to: "go.mod")
        try fixture.write("module example.com/codegen\n\ngo 1.22\n", to: "tools/go.mod")
        try fixture.write(Self.main(function: "Total", guardLines: ""), to: "main.go")
        try fixture.write(Self.main(function: "Generate", guardLines: ""), to: "tools/main.go")
        try fixture.commit("base")
        let guardLines = "\tif x < 0 {\n\t\treturn 0\n\t}\n"
        try fixture.write(Self.main(function: "Total", guardLines: guardLines), to: "main.go")
        try fixture.write(Self.main(function: "Generate", guardLines: guardLines), to: "tools/main.go")
        try fixture.commit("target")
        return fixture
    }

    private static func main(function: String, guardLines: String) -> String {
        "package main\n\nfunc \(function)(x int) int {\n\(guardLines)\treturn x * 2\n}\n"
    }

    /// A Go coverage profile of both target files, as each module's `go test -coverprofile` writes it: the early
    /// return never ran, everything else did.
    private static let profile = ["example.com/m", "example.com/codegen"].map { module in
        "\(module)/main.go:3.25,4.11 1 1\n\(module)/main.go:4.11,6.3 1 0\n\(module)/main.go:7.2,7.14 1 1\n"
    }.reduce("mode: set\n", +)
}
