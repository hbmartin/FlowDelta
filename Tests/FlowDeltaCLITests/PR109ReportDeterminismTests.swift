import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

/// A follow-up to the review of #109, through the built `flowdelta` executable: the full JSON report of two commits
/// is the same in every process that writes it, though Swift seeds its hashing anew in each process, when two changed
/// files' paths differ only in how an accent is composed.
final class PR109ReportDeterminismTests: XCTestCase {
    /// `café`, its accent precomposed.
    private static let precomposed = "caf\u{E9}"
    /// `café`, its accent decomposed.
    private static let decomposed = "cafe\u{301}"

    /// Each spelling of `café` holds a `Box.swift` whose generic function changes. The saved type scopes share one
    /// path key between the two files, and the key took the spelling of whichever file a process read first, so runs
    /// wrote two reports. Every run now writes the decomposed spelling, which sorts first by its bytes, with the
    /// scopes of both files under it.
    func testAFullJSONReportOfTwinPathsIsTheSameInEveryProcess() throws {
        let fixture = try temporaryGitFixture()
        func files(changed: Bool) -> [(path: String, text: String)] {
            [(Self.decomposed, "a", "Item"), (Self.precomposed, "b", "Value")].map { directory, name, parameter in
                let body = changed ? "    print(x)\n    return x\n" : "    x\n"
                return (
                    "\(directory)/Box.swift",
                    "func \(name)<\(parameter)>(_ x: \(parameter)) -> \(parameter) {\n\(body)}\n"
                )
            }
        }
        let base = try commitTree(files(changed: false), in: fixture)
        let target = try commitTree(files(changed: true), in: fixture)
        let executable = try Self.flowdelta()

        let reports = try (0 ..< 16).map { run in
            let output = fixture.directory.appending(path: "report-\(run).json")
            try Self.analyze(base, target, writingTo: output, with: executable, in: fixture)
            return try Data(contentsOf: output)
        }

        let counts = Dictionary(reports.map { ($0, 1) }, uniquingKeysWith: +).values.sorted(by: >)
        XCTAssertEqual(counts.count, 1, "\(reports.count) processes wrote different reports, \(counts) times each")
        let report = try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: XCTUnwrap(reports.first)).report
        let scopes = try XCTUnwrap(report.concernTypeScopes)
        XCTAssertEqual(scopes.keys.map { Array($0.utf8) }, [Array("\(Self.decomposed)/Box.swift".utf8)])
        XCTAssertEqual(scopes.values.flatMap(\.values).sorted { $0.lexicographicallyPrecedes($1) }, [
            ["Item"],
            ["Value"]
        ])
    }

    // MARK: Support

    /// The `flowdelta` executable that the build put beside the test bundle or one of its parent directories.
    private static func flowdelta() throws -> URL {
        let starts = [
            Bundle(for: Self.self).bundleURL,
            URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        ]
        let candidates = starts.flatMap { start in
            (0 ..< 5).reduce(into: [start]) { parents, _ in
                if let location = parents.last {
                    parents.append(location.deletingLastPathComponent())
                }
            }.map { $0.appending(path: "flowdelta") }
        }
        return try XCTUnwrap(
            candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) },
            "Expected a built flowdelta CLI beside the test bundle"
        )
    }

    /// Runs `flowdelta analyze` of the two commits in its own process, writing the full JSON report to `output`.
    private static func analyze(
        _ base: String,
        _ target: String,
        writingTo output: URL,
        with executable: URL,
        in fixture: GitFixture
    ) throws {
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = fixture.directory
        process.environment = fixture.environment
        process.arguments = ["analyze", base, target, "--format", "json", "--output", output.path]
        let errors = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(bytes: message, encoding: .utf8) ?? "")
    }

    /// Commits `files` as the fixture's whole tree, through git's standard input, and returns the commit's object ID.
    /// Foundation on macOS decomposes the accents of the arguments it passes, and its file systems hold only one of
    /// two names that differ in their normalization, so the paths never reach git as arguments or files.
    private func commitTree(_ files: [(path: String, text: String)], in fixture: GitFixture) throws -> String {
        var entries = Data()
        for file in files {
            let blob = try git(["hash-object", "-w", "--stdin"], input: Data(file.text.utf8), in: fixture)
            entries += Data("100644 \(blob)\t".utf8) + Data(file.path.utf8) + Data([0])
        }
        try fixture.git("read-tree", "--empty")
        _ = try git(["update-index", "-z", "--index-info"], input: entries, in: fixture)
        try fixture.git("commit", "-q", "--allow-empty", "-m", "tree")
        return try fixture.objectID("HEAD")
    }

    /// Runs git in the fixture with `input`, saved to a file in its `.git` directory, on its standard input, and
    /// returns its trimmed standard output.
    private func git(_ arguments: [String], input: Data, in fixture: GitFixture) throws -> String {
        let inputFile = fixture.directory.appending(path: ".git/flowdelta-test-input")
        try input.write(to: inputFile)
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = fixture.directory
        process.environment = fixture.environment
        process.arguments = arguments
        process.standardInput = try FileHandle(forReadingFrom: inputFile)
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(bytes: data, encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "PR109ReportDeterminismTests", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")): \(text)"
            ])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
