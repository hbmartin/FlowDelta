import FlowDeltaCore
import FlowDeltaIndexStore
import Foundation

/// A Swift module named `Fixture`, compiled as a library with an index store in a temporary directory.
struct IndexStoreFixture {
    let root: URL
    let enricher: IndexStoreCallGraphEnricher
    /// The absolute paths of the module's files, in path order.
    let sourceFiles: [String]

    /// Writes `files`, keyed by paths relative to the fixture's root, and compiles them.
    init(files: [String: String]) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlowDeltaIndexStoreFixture-\(UUID().uuidString)", isDirectory: true)
        let store = root.appendingPathComponent("index", isDirectory: true)
        let database = root.appendingPathComponent("database", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
        var sources: [String] = []
        for (path, text) in files.sorted(by: { $0.key < $1.key }) {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(text.utf8).write(to: url, options: .atomic)
            sources.append(url.path)
        }
        sourceFiles = sources

        let compiler = try Self.run("/usr/bin/xcrun", arguments: ["--find", "swiftc"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sdk = try Self.run("/usr/bin/xcrun", arguments: ["--sdk", "macosx", "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let architecture = try Self.run("/usr/bin/uname", arguments: ["-m"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let library = URL(fileURLWithPath: compiler)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("lib/libIndexStore.dylib")
        try Self.run(compiler, arguments: [
            "-sdk", sdk,
            "-target", "\(architecture)-apple-macos15.0",
            "-index-store-path", store.path,
            "-index-ignore-system-modules",
            "-module-name", "Fixture",
            "-parse-as-library",
            "-emit-library"
        ] + sources + ["-o", root.appendingPathComponent("libFixture.dylib").path])
        enricher = try IndexStoreCallGraphEnricher(configuration: IndexStoreConfiguration(
            storePath: store.path,
            databasePath: database.path,
            libraryPath: library.path
        ))
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    /// An internal node of a callable on zero-based `lines` of `path`, which is relative to the fixture's root.
    static func node(
        _ id: StableID,
        _ name: String,
        path: String,
        lines: ClosedRange<Int>,
        state: DeltaState = .modified
    ) -> CallGraphNode {
        CallGraphNode(
            id: id,
            name: name,
            path: path,
            range: SourceRange(
                start: SourceLocation(utf8Offset: 0, utf16Offset: 0, line: lines.lowerBound, utf16Column: 0),
                end: SourceLocation(utf8Offset: 1, utf16Offset: 1, line: lines.upperBound, utf16Column: 1)
            ),
            state: state
        )
    }

    @discardableResult
    static func run(_ executable: String, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "IndexStoreFixture",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: String(data: errorData, encoding: .utf8) ?? "<non-UTF-8 error>"
                ]
            )
        }
        return String(data: outputData, encoding: .utf8) ?? ""
    }
}
