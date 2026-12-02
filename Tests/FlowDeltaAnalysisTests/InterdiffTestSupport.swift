import FlowDeltaAnalysis
import FlowDeltaCore
import Foundation
import XCTest

/// Swift sources for interdiff tests, and reports that compare them without Git.
enum InterdiffSources {
    static let path = "Sources/Orders.swift"

    static let shippingTotal = """
    func shippingTotal(items: [Int]) -> Int {
        var total = 0
        for item in items {
            total += item
        }
        return total
    }
    """

    static let guardedShippingTotal = """
    func shippingTotal(items: [Int]) -> Int {
        guard !items.isEmpty else { return 0 }
        var total = 0
        for item in items {
            total += item
        }
        return total
    }
    """

    static func auditOrder(valid: String = "id > 0", print: String? = nil) -> String {
        let printed = print.map { "\n    print(\($0))" } ?? ""
        return """
        func auditOrder(id: Int) -> Bool {
            let valid = \(valid)\(printed)
            return valid
        }
        """
    }

    static let legacyCheck = """
    func legacyCheck(flag: Bool) -> Bool {
        return flag
    }
    """

    static func discount(rate: String = "10") -> String {
        """
        func discount(price: Int) -> Int {
            return price - price / \(rate)
        }
        """
    }

    static let newHelper = """
    func roundedTotal(value: Int) -> Int {
        let rounded = (value + 5) / 10 * 10
        return rounded
    }
    """

    static func file(_ functions: String...) -> String {
        functions.joined(separator: "\n\n") + "\n"
    }

    /// Analyzes one iteration: every path in `base` and `target` whose text differs.
    static func report(
        base: [String: String],
        target: [String: String],
        revisions: (base: String, target: String),
        limits: AnalysisLimits = .default
    ) throws -> RevisionFlowDeltaReport {
        let paths = Set(base.keys).union(target.keys).sorted()
        let files = paths.compactMap { path -> FileComparison? in
            guard base[path] != target[path] else { return nil }
            return FileComparison(
                old: base[path].map { snapshot(path, revision: revisions.base, text: $0) },
                new: target[path].map { snapshot(path, revision: revisions.target, text: $0) }
            )
        }
        let comparison = RevisionComparison(
            base: RevisionIdentity(revisions.base),
            target: RevisionIdentity(revisions.target),
            files: files
        )
        return try FlowDeltaAnalyzer().analyze(comparison, limits: limits)
    }

    static func snapshot(_ path: String, revision: String, text: String) -> SourceSnapshot {
        SourceSnapshot(
            path: path,
            revision: RevisionIdentity(revision),
            language: SourceLanguage(path: path) ?? .swift,
            text: text
        )
    }
}

/// A Git repository in a temporary directory that loads comparisons the way a revision provider does, with plain
/// `git` commands, so the analysis tests need no Git library.
final class InterdiffGitRepository: @unchecked Sendable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlowDeltaInterdiffTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try git("config", "user.name", "FlowDelta Tests")
        try git("config", "user.email", "flowdelta@example.invalid")
        try git("config", "commit.gpgsign", "false")
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func write(_ text: String, to path: String) throws {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file, options: .atomic)
    }

    /// Commits every change and returns the new commit's ID.
    @discardableResult
    func commit(_ message: String) throws -> String {
        try git("add", "-A")
        try git("commit", "-q", "-m", message)
        return try objectID("HEAD")
    }

    func objectID(_ revision: String) throws -> String {
        try git("rev-parse", "--verify", revision).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The comparison of two commits: every changed file's text on each side.
    func comparison(_ spec: RevisionSpec) throws -> RevisionComparison {
        guard case let .commit(baseName) = spec.base, case let .commit(targetName) = spec.target else {
            throw NSError(domain: "InterdiffGitRepository", code: 1)
        }
        let base = try objectID(baseName)
        let target = try objectID(targetName)
        let paths = try git("diff", "--name-only", base, target).split(separator: "\n").map(String.init)
        let files = paths.map { path in
            FileComparison(
                old: (try? git("show", "\(base):\(path)")).map {
                    InterdiffSources.snapshot(path, revision: base, text: $0)
                },
                new: (try? git("show", "\(target):\(path)")).map {
                    InterdiffSources.snapshot(path, revision: target, text: $0)
                }
            )
        }
        return RevisionComparison(base: RevisionIdentity(base), target: RevisionIdentity(target), files: files)
    }

    @discardableResult
    func git(_ arguments: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", url.path] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "InterdiffGitRepository",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")) failed"]
            )
        }
        return try XCTUnwrap(String(bytes: data, encoding: .utf8))
    }
}
