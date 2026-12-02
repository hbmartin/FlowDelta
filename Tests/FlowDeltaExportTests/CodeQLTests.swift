import FlowDeltaCore
import FlowDeltaExport
import XCTest

final class CodeQLTests: XCTestCase {
    private let ranges = AffectedRanges(base: "base", target: "target", scope: .impact, files: [
        AffectedRanges.File(path: "Sources/B.swift", ranges: [.init(1, 1)]),
        AffectedRanges.File(path: "Sources/A.swift", ranges: [.init(5, 6), .init(11, 13)])
    ])

    func testWritesRestrictAlertsToRowsWithPathsUnderTheSourceRoot() {
        let value = CodeQLExtensionExporter(sourceRoot: "/work/repo/").render(ranges)

        XCTAssertEqual(value, """
        # FlowDelta impact ranges for CodeQL diff-informed queries.
        extensions:
          - addsTo:
              pack: codeql/util
              extensible: restrictAlertsTo
              checkPresence: false
            data:
              - ["/work/repo/Sources/A.swift", 5, 6]
              - ["/work/repo/Sources/A.swift", 11, 13]
              - ["/work/repo/Sources/B.swift", 1, 1]

        """)
    }

    func testPathsWithoutASourceRootAreWrittenAsTheReportNamesThem() {
        let value = CodeQLExtensionExporter().render(ranges)

        XCTAssertTrue(value.contains("      - [\"Sources/A.swift\", 5, 6]\n"), value)
    }

    func testSourceRootsUseForwardSlashesAndAbsolutePathsAreKept() {
        let ranges = AffectedRanges(base: "b", target: "t", scope: .changed, files: [
            AffectedRanges.File(path: "/already/absolute.swift", ranges: [.init(2, 2)]),
            AffectedRanges.File(path: "src/a.swift", ranges: [.init(3, 4)])
        ])

        let windows = CodeQLExtensionExporter(sourceRoot: #"C:\work\repo\"#).render(ranges)
        XCTAssertTrue(windows.contains("      - [\"C:/work/repo/src/a.swift\", 3, 4]\n"), windows)
        XCTAssertTrue(windows.contains("      - [\"/already/absolute.swift\", 2, 2]\n"), windows)

        let root = CodeQLExtensionExporter(sourceRoot: "/").render(ranges)
        XCTAssertTrue(root.contains("      - [\"/src/a.swift\", 3, 4]\n"), root)
    }

    /// An empty `restrictAlertsTo` restricts nothing, so no ranges is written as a row that matches no file.
    func testNoRangesRestrictAlertsToNothing() {
        let empty = AffectedRanges(base: "b", target: "t", scope: .changed, files: [])
        let value = CodeQLExtensionExporter(sourceRoot: "/repo").render(empty)

        XCTAssertTrue(value.hasSuffix("    data:\n      - [\"\", 0, 0]\n"), value)
    }

    func testPathsAreYAMLDoubleQuotedWithEscapes() {
        let path = "dir \"q\"\\b\té\n\u{1B}\u{85}\u{2028}\u{FEFF}😀.swift"
        let ranges = AffectedRanges(base: "b", target: "t", scope: .changed, files: [
            AffectedRanges.File(path: path, ranges: [.init(1, 2)])
        ])
        let value = CodeQLExtensionExporter().render(ranges)

        XCTAssertTrue(
            value.contains(#"      - ["dir \"q\"\\b\té\n\u001B\u0085\u2028\uFEFF😀.swift", 1, 2]"#),
            value
        )
    }

    func testRendersAReportInTheChosenScope() {
        let change = InteropFixture.change(
            old: InteropFixture.entity("f", lines: 0 ... 9),
            new: InteropFixture.entity("f", lines: 0 ... 9)
        )
        let function = InteropFixture.function(change, nodes: [
            InteropFixture.node("changed", .modified, line: 2),
            InteropFixture.node("affected", .affected, line: 4, triggers: ["changed"])
        ])
        let report = InteropFixture.report([change], functions: [function])
        let exporter = CodeQLExtensionExporter(sourceRoot: "/r")

        XCTAssertEqual(
            exporter.render(report, scope: .changed),
            exporter.render(AffectedRanges(report: report, scope: .changed))
        )
        XCTAssertTrue(exporter.render(report).contains("- [\"/r/Sources/A.swift\", 5, 5]"), "Impact is the default")
        XCTAssertTrue(exporter.render(report, scope: .functions).hasPrefix("# FlowDelta functions ranges"))
    }

    func testPackManifestTargetsTheUtilPack() {
        XCTAssertEqual(
            CodeQLExtensionExporter.packManifest(name: "flowdelta/affected-ranges", extensionFile: "ranges.yml"),
            """
            name: "flowdelta/affected-ranges"
            version: 0.0.0
            library: true
            extensionTargets:
              codeql/util: "*"
            dataExtensions:
              - "ranges.yml"

            """
        )
    }
}
