@testable import FlowDeltaCommandLine
import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class OutputWriterTests: XCTestCase {
    func testRegularOutputPreservesPermissionsAndCreatesPrivateFilesWithLongNames() throws {
        let directory = try savedReportDirectory()
        let files = FileManager.default
        let old = directory.appending(path: "old.json")
        try Data("original".utf8).write(to: old)
        try files.setAttributes([.posixPermissions: 0o640], ofItemAtPath: old.path)
        let new = String(repeating: "x", count: 230) + ".json"
        let harness = CommandHarness(directory: directory)

        XCTAssertEqual(
            harness.run(["--report", "report.json", "--format", "json", "-o", "old.json", "--emit", "json=\(new)"]),
            0,
            harness.standardError.text
        )
        XCTAssertEqual(try files.attributesOfItem(atPath: old.path)[.posixPermissions] as? Int, 0o640)
        let created = directory.appending(path: new)
        XCTAssertEqual(try files.attributesOfItem(atPath: created.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try Data(contentsOf: old), try Data(contentsOf: created))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: directory.path).sorted(), ["old.json", "report.json", new])
    }

    func testStagingANewOutputDoesNotReplaceALateDestination() throws {
        let directory = try temporaryDirectory()
        let target = directory.appending(path: "report.txt")
        let sentinel = Data("new arrival".utf8)

        do {
            let staged = try StagedFile(Data("staged output".utf8), replacing: target, path: "report.txt")
            try sentinel.write(to: target)
            XCTAssertThrowsError(try staged.commit()) { error in
                guard case let OutputWriterError.fileWriteFailed(path, _) = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
                XCTAssertEqual(path, "report.txt")
            }
        }

        XCTAssertEqual(try Data(contentsOf: target), sentinel)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["report.txt"])
    }

    func testOutputsNamingOneFileByCaseAreUsageErrorsOnACaseInsensitiveVolume() throws {
        let directory = try savedReportDirectory()
        try "probe".write(to: directory.appending(path: "Probe"), atomically: true, encoding: .utf8)
        guard FileManager.default.fileExists(atPath: directory.appending(path: "probe").path) else {
            throw XCTSkip("The temporary volume is case-sensitive.")
        }
        let harness = CommandHarness(directory: directory)
        XCTAssertEqual(harness.run(["--report", "report.json", "-o", "Report.md", "--emit", "json=report.md"]), 64)
        XCTAssertTrue(harness.standardError.text.contains("Report.md and report.md are the same file"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: "report.md").path))
    }

    func testOutputsNamingOneFileThroughASymlinkedDirectoryAreUsageErrors() throws {
        let directory = try savedReportDirectory()
        try FileManager.default.createDirectory(
            at: directory.appending(path: "real", directoryHint: .isDirectory),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            atPath: directory.appending(path: "link").path,
            withDestinationPath: "real"
        )
        let harness = CommandHarness(directory: directory)
        XCTAssertEqual(harness.run(["--report", "report.json", "-o", "real/a.md", "--emit", "json=link/a.md"]), 64)
        XCTAssertTrue(harness.standardError.text.hasPrefix("Error: real/a.md and link/a.md are the same file."))
        XCTAssertTrue(harness.standardError.text.contains("See 'flowdelta analyze --help'"))
    }

    func testOutputsResolveRelativePathsInTheCommandsCurrentDirectory() throws {
        let directory = try savedReportDirectory()
        XCTAssertNotEqual(directory.path, FileManager.default.currentDirectoryPath)
        let duplicate = CommandHarness(directory: directory)
        let absolute = directory.appending(path: "a.md").path
        XCTAssertEqual(duplicate.run(["--report", "report.json", "-o", "a.md", "--emit", "json=\(absolute)"]), 64)

        let distinct = CommandHarness(directory: directory)
        XCTAssertEqual(distinct.run(["--report", "report.json", "-o", "a.md", "--emit", "json=b.json"]), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: absolute))
    }

    func testATildeNamesTheHomeDirectory() throws {
        let home = try savedReportDirectory()
        let harness = try CommandHarness(environment: ["HOME": home.path], directory: temporaryDirectory())
        XCTAssertEqual(harness.run(["--report", "~/report.json", "-o", "~/report.md", "--format", "markdown"]), 0)
        XCTAssertEqual(
            try String(contentsOf: home.appending(path: "report.md"), encoding: .utf8),
            try FlowDeltaReportExporter().render(emptyReport(), format: .markdown)
        )
        let context = CommandHarness(environment: ["HOME": "/home/flow"]).context
        XCTAssertEqual(context.fileURL("~").path, "/home/flow")
        XCTAssertEqual(context.fileURL("~/x.json").path, "/home/flow/x.json")
        XCTAssertTrue(context.fileURL("~other/x.json").path.hasSuffix("/~other/x.json"))
        XCTAssertEqual(CommandHarness(environment: [:]).context.fileURL("~/x.json").lastPathComponent, "x.json")
    }

    func testAFailedOutputLeavesEarlierFilesUntouched() throws {
        let directory = try savedReportDirectory()
        let first = directory.appending(path: "first.md")
        try "old".write(to: first, atomically: true, encoding: .utf8)
        let harness = CommandHarness(directory: directory)
        let status = harness.run([
            "--report", "report.json", "--format", "markdown", "-o", "first.md", "--emit", "json=missing/x.json"
        ])
        XCTAssertEqual(status, 1)
        XCTAssertTrue(harness.standardError.text.hasPrefix("Error: Could not write missing/x.json: "))
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "old")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
            ["first.md", "report.json"]
        )
    }

    func testSymlinkedOutputsReplaceTheirTargets() throws {
        let directory = try savedReportDirectory()
        try "old".write(to: directory.appending(path: "real.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            atPath: directory.appending(path: "link.md").path,
            withDestinationPath: "real.md"
        )
        try FileManager.default.createSymbolicLink(
            atPath: directory.appending(path: "dangling.json").path,
            withDestinationPath: "created.json"
        )
        let harness = CommandHarness(directory: directory)
        let status = harness.run([
            "--report", "report.json", "--format", "markdown", "-o", "link.md", "--emit", "json=dangling.json"
        ])
        XCTAssertEqual(status, 0, harness.standardError.text)

        let files = FileManager.default
        XCTAssertEqual(
            try files.destinationOfSymbolicLink(atPath: directory.appending(path: "link.md").path),
            "real.md"
        )
        XCTAssertEqual(
            try files.destinationOfSymbolicLink(atPath: directory.appending(path: "dangling.json").path),
            "created.json"
        )
        XCTAssertEqual(
            try String(contentsOf: directory.appending(path: "real.md"), encoding: .utf8),
            try FlowDeltaReportExporter().render(emptyReport(), format: .markdown)
        )
        XCTAssertEqual(
            try String(contentsOf: directory.appending(path: "created.json"), encoding: .utf8),
            try FlowDeltaReportExporter().render(emptyReport(), format: .json)
        )
    }

    func testDevicesAndFIFOsAreWrittenInPlace() throws {
        let directory = try savedReportDirectory()
        let fifo = directory.appending(path: "report.fifo").path
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        let reader = open(fifo, O_RDWR | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(reader, 0)
        defer { close(reader) }

        let harness = CommandHarness(directory: directory)
        let status = harness.run([
            "--report", "report.json", "--format", "markdown", "-o", "report.fifo", "--emit", "json=/dev/null"
        ])
        XCTAssertEqual(status, 0, harness.standardError.text)

        var buffer = [UInt8](repeating: 0, count: 65536)
        let count = read(reader, &buffer, buffer.count)
        XCTAssertEqual(
            String(bytes: buffer.prefix(max(count, 0)), encoding: .utf8),
            try FlowDeltaReportExporter().render(emptyReport(), format: .markdown)
        )
        var info = stat()
        XCTAssertEqual(lstat(fifo, &info), 0)
        XCTAssertEqual(UInt32(info.st_mode) & UInt32(S_IFMT), UInt32(S_IFIFO))
    }

    func testFileDescriptorWriterWaitsForANonBlockingReader() async throws {
        let pipe = Pipe()
        let descriptor = pipe.fileHandleForWriting.fileDescriptor
        XCTAssertEqual(fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK), 0)
        let text = String(repeating: "flow delta\n", count: 40000)
        let reader = Task.detached { pipe.fileHandleForReading.readDataToEndOfFile() }
        try CommandOutputStream.fileDescriptor(descriptor).write(text)
        try pipe.fileHandleForWriting.close()
        let data = await reader.value
        XCTAssertEqual(String(bytes: data, encoding: .utf8), text)
    }

    /// A temporary directory holding an empty report at `report.json`.
    private func savedReportDirectory() throws -> URL {
        let directory = try temporaryDirectory()
        try CommandRunnerTests.emptyReportJSON.write(
            to: directory.appending(path: "report.json"),
            atomically: true,
            encoding: .utf8
        )
        return directory
    }

    private func emptyReport() throws -> RevisionFlowDeltaReport {
        try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(CommandRunnerTests.emptyReportJSON.utf8))
            .report
    }
}
