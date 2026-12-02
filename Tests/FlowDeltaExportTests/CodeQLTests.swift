import FlowDeltaCore
import FlowDeltaExport
import XCTest

final class CodeQLTests: XCTestCase {
    private let ranges = AffectedRanges(base: "base", target: "target", scope: .impact, files: [
        AffectedRanges.File(path: "Sources/B.swift", ranges: [.init(1, 1)]),
        AffectedRanges.File(path: "Sources/A.swift", ranges: [.init(5, 6), .init(11, 13)])
    ])

    func testWritesRestrictAlertsToRowsWithPathsUnderTheSourceRoot() throws {
        let value = try CodeQLExtensionExporter(sourceRoot: "/work/repo/").render(ranges)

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

    /// CodeQL matches absolute paths only, so a missing or relative root would make every row match nothing.
    func testTheSourceRootMustBeAbsolute() {
        for root in ["", " ", "repo", "./repo", "~/repo", "C:", "C:repo", "1:/repo"] {
            XCTAssertThrowsError(try CodeQLExtensionExporter(sourceRoot: root), root) { error in
                XCTAssertEqual(error as? CodeQLExtensionError, .sourceRootNotAbsolute(root))
            }
        }
    }

    func testTheSourceRootIsNormalizedWithForwardSlashesAndNoTrailingSlash() throws {
        let roots = [
            ("/work//repo/./src/../", "/work/repo"),
            ("/a/../../b", "/b"),
            ("/", "/"),
            ("///", "/"),
            ("//", "/"),
            (#"C:\work\repo\"#, "C:/work/repo"),
            ("c:/", "c:/"),
            (#"\\server\share\repo\"#, "//server/share/repo")
        ]
        for (root, normalized) in roots {
            XCTAssertEqual(try CodeQLExtensionExporter(sourceRoot: root).sourceRoot, normalized, root)
        }
    }

    func testPathsJoinTheSourceRootAndAbsolutePathsAreKept() throws {
        let ranges = AffectedRanges(base: "b", target: "t", scope: .changed, files: [
            AffectedRanges.File(path: "/already/absolute.swift", ranges: [.init(2, 2)]),
            AffectedRanges.File(path: #"D:\abs\b.swift"#, ranges: [.init(5, 5)]),
            AffectedRanges.File(path: "src/a.swift", ranges: [.init(3, 4)])
        ])

        let windows = try CodeQLExtensionExporter(sourceRoot: #"C:\work\repo\"#).render(ranges)
        XCTAssertTrue(windows.contains("      - [\"C:/work/repo/src/a.swift\", 3, 4]\n"), windows)
        XCTAssertTrue(windows.contains("      - [\"/already/absolute.swift\", 2, 2]\n"), windows)
        XCTAssertTrue(windows.contains(#"      - ["D:\\abs\\b.swift", 5, 5]"#), windows)

        for root in ["/", "C:/"] {
            let value = try CodeQLExtensionExporter(sourceRoot: root).render(ranges)
            XCTAssertTrue(value.contains("      - [\"\(root)src/a.swift\", 3, 4]\n"), value)
        }
    }

    /// An empty `restrictAlertsTo` restricts nothing, so no ranges is written as a row that matches no file.
    func testNoRangesRestrictAlertsToNothing() throws {
        let empty = AffectedRanges(base: "b", target: "t", scope: .changed, files: [])
        let value = try CodeQLExtensionExporter(sourceRoot: "/repo").render(empty)

        XCTAssertTrue(value.hasSuffix("    data:\n      - [\"\", 0, 0]\n"), value)
    }

    /// A changed path whose lines FlowDelta cannot name is written whole, so that it never restricts to nothing.
    func testChangedPathsWithoutLinesAreWrittenWhole() throws {
        let exporter = try CodeQLExtensionExporter(sourceRoot: "/repo")
        let empty = RevisionFlowDeltaReport(base: .init("b"), target: .init("t"), files: [])
        let module = InteropFixture.file("pkg/mod.py", language: .python, old: "print(1)\n", new: "print(2)\n")
        let modules = RevisionFlowDeltaReport(base: .init("b"), target: .init("t"), files: [module])

        XCTAssertTrue(exporter.render(empty).hasSuffix("    data:\n      - [\"\", 0, 0]\n"))
        XCTAssertTrue(
            exporter.render(modules).hasSuffix("    data:\n      - [\"/repo/pkg/mod.py\", 0, 0]\n"),
            exporter.render(modules)
        )
        XCTAssertTrue(
            exporter.render(empty, additionalChangedPaths: ["build.gradle"])
                .hasSuffix("    data:\n      - [\"/repo/build.gradle\", 0, 0]\n")
        )
    }

    func testPathsAreYAMLDoubleQuotedWithEscapes() throws {
        let path = "dir \"q\"\\b\té\n\u{1B}\u{85}\u{2028}\u{FEFF}😀.swift"
        let ranges = AffectedRanges(base: "b", target: "t", scope: .changed, files: [
            AffectedRanges.File(path: path, ranges: [.init(1, 2)])
        ])
        let value = try CodeQLExtensionExporter(sourceRoot: "/r").render(ranges)

        XCTAssertTrue(
            value.contains(#"      - ["/r/dir \"q\"\\b\té\n\u001B\u0085\u2028\uFEFF😀.swift", 1, 2]"#),
            value
        )
    }

    func testRendersAReportInTheChosenScope() throws {
        let change = InteropFixture.change(
            old: InteropFixture.entity("f", lines: 0 ... 9),
            new: InteropFixture.entity("f", lines: 0 ... 9)
        )
        let function = InteropFixture.function(change, nodes: [
            InteropFixture.node("changed", .modified, line: 2),
            InteropFixture.node("affected", .affected, line: 4, triggers: ["changed"])
        ])
        let report = InteropFixture.report([change], functions: [function])
        let exporter = try CodeQLExtensionExporter(sourceRoot: "/r")

        XCTAssertEqual(
            exporter.render(report, scope: .changed),
            exporter.render(AffectedRanges(report: report, scope: .changed))
        )
        XCTAssertTrue(exporter.render(report).contains("- [\"/r/Sources/A.swift\", 5, 5]"), "Impact is the default")
        XCTAssertTrue(exporter.render(report, scope: .functions).hasPrefix("# FlowDelta functions ranges"))
        XCTAssertEqual(
            exporter.render(report, scope: .changed, noise: .hideCosmetic, additionalChangedPaths: ["x.gradle"]),
            exporter.render(AffectedRanges(
                report: report,
                scope: .changed,
                noise: .hideCosmetic,
                additionalChangedPaths: ["x.gradle"]
            ))
        )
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
