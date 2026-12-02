import FlowDeltaAnalysis
import FlowDeltaCore
import Foundation
import XCTest

/// The conflict analyzer compares two branches of a real repository with their merge base.
final class FlowConflictAnalyzerTests: XCTestCase {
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

    /// A repository whose base commit has `Cart.swift`, with branches `a`, `b` and `c` off it: `a` and `b` change
    /// `shippingTotal`, `c` changes only `label()`.
    private func makeRepository() throws -> ConflictScratchRepository {
        let repository = try ConflictScratchRepository()
        let base = try repository.commit(["Sources/Cart.swift": Self.base], message: "Base")
        try repository.branch("a", from: base, files: ["Sources/Cart.swift": Self.base
                .replacingOccurrences(of: "item.price * rate", with: "item.price * rate + 1")
                .replacingOccurrences(of: "return total", with: "return total + 1")])
        try repository.branch("b", from: base, files: ["Sources/Cart.swift": Self.base
                .replacingOccurrences(of: "total += price", with: "total += price + 2")
                .replacingOccurrences(of: "return total", with: "return total - 1")])
        try repository.branch("c", from: base, files: ["Sources/Cart.swift": Self.base
                .replacingOccurrences(of: "\"cart\"", with: "\"basket\"")])
        return repository
    }

    func testSpecsCompareEachBranchWithTheMergeBaseOrTheGivenBase() throws {
        let mergeBase = try FlowConflictAnalyzer.specs(left: "a", right: "b")
        XCTAssertEqual(mergeBase.left, try RevisionSpec(base: .mergeBase("a", "b"), target: .commit("a")))
        XCTAssertEqual(mergeBase.right, try RevisionSpec(base: .mergeBase("a", "b"), target: .commit("b")))

        let given = try FlowConflictAnalyzer.specs(left: "a", right: "b", base: "main")
        XCTAssertEqual(given.left, .commits("main", "a"))
        XCTAssertEqual(given.right, .commits("main", "b"))
    }

    func testBranchesChangingTheSameFunctionGetSameStatementAndDataConfluence() async throws {
        let repository = try makeRepository()
        let preview = try await FlowConflictAnalyzer().preview(left: "a", right: "b") { spec in
            try repository.comparison(spec)
        }

        let kinds = Set(preview.findings.map(\.kind))
        XCTAssertTrue(kinds.contains(.sameStatement), "\(preview.findings.map(\.prompt))")
        XCTAssertTrue(kinds.contains(.dataConfluence), "\(preview.findings.map(\.prompt))")
        XCTAssertEqual(preview.base, try RevisionIdentity(repository.git("merge-base", "a", "b")))
        XCTAssertEqual(preview.left, try RevisionIdentity(repository.git("rev-parse", "a")))
        XCTAssertEqual(preview.right, try RevisionIdentity(repository.git("rev-parse", "b")))
        let same = try XCTUnwrap(preview.findings.first { $0.kind == .sameStatement })
        XCTAssertEqual(same.left.label, "return total + 1")
        XCTAssertEqual(same.right.label, "return total - 1")
        XCTAssertEqual(same.path, "Sources/Cart.swift")
        let data = try XCTUnwrap(preview.findings.first { $0.kind == .dataConfluence })
        XCTAssertEqual(data.symbol, "price")
    }

    func testAGivenBaseGivesTheSamePreview() async throws {
        let repository = try makeRepository()
        let mergeBase = try repository.git("merge-base", "a", "b")
        let load: FlowConflictAnalyzer.LoadComparison = { spec in try repository.comparison(spec) }

        let implied = try await FlowConflictAnalyzer().preview(left: "a", right: "b", loadComparison: load)
        let given = try await FlowConflictAnalyzer().preview(
            left: "a",
            right: "b",
            base: mergeBase,
            loadComparison: load
        )

        XCTAssertEqual(given, implied)
    }

    func testDisjointEditsProduceNothing() async throws {
        let repository = try makeRepository()
        let preview = try await FlowConflictAnalyzer().preview(left: "a", right: "c") { spec in
            try repository.comparison(spec)
        }

        XCTAssertEqual(preview.findings, [], "\(preview.findings.map(\.prompt))")
        XCTAssertEqual(preview.omittedCount, 0)
    }

    func testTheLimitAndHopsReachThePreview() async throws {
        let repository = try makeRepository()
        let preview = try await FlowConflictAnalyzer().preview(
            left: "a",
            right: "b",
            options: FlowConflictOptions(maxFindings: 1)
        ) { spec in
            try repository.comparison(spec)
        }

        XCTAssertEqual(preview.findings.map(\.kind), [.sameStatement])
        XCTAssertGreaterThan(preview.omittedCount, 0)
    }
}

/// A Git repository in a temporary directory that loads revision comparisons with the git command-line tool, removed
/// when released.
///
/// FlowDeltaAnalysisTests does not depend on FlowDeltaGit, so it reads blobs with `git show` itself, as
/// `GitCLIRevisionProvider` would for commits.
final class ConflictScratchRepository: @unchecked Sendable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlowDeltaConflictTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try git("init", "-q")
        try git("config", "user.name", "FlowDelta Tests")
        try git("config", "user.email", "flowdelta@example.invalid")
        try git("config", "commit.gpgsign", "false")
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    /// Writes `files`, commits them and returns the commit ID.
    @discardableResult
    func commit(_ files: [String: String], message: String) throws -> String {
        for (path, text) in files.sorted(by: { $0.key < $1.key }) {
            let file = url.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(text.utf8).write(to: file)
        }
        try git("add", "-A")
        try git("commit", "-q", "-m", message)
        return try git("rev-parse", "HEAD")
    }

    /// Creates `name` at `base` with one commit that writes `files`.
    func branch(_ name: String, from base: String, files: [String: String]) throws {
        try git("checkout", "-q", "-b", name, base)
        try commit(files, message: name)
    }

    /// The comparison `spec` names, for commit and merge-base endpoints.
    func comparison(_ spec: RevisionSpec) throws -> RevisionComparison {
        let base = try commitID(spec.base)
        let target = try commitID(spec.target)
        let paths = try git("diff", "--name-only", base, target).split(separator: "\n").map(String.init)
        let files = try paths.compactMap { path -> FileComparison? in
            guard let language = SourceLanguage(path: path) else { return nil }
            func snapshot(_ revision: String) throws -> SourceSnapshot? {
                guard (try? git("cat-file", "-e", "\(revision):\(path)")) != nil else { return nil }
                let text = try git("show", "\(revision):\(path)", trimming: false)
                return SourceSnapshot(path: path, revision: RevisionIdentity(revision), language: language, text: text)
            }
            return try FileComparison(old: snapshot(base), new: snapshot(target))
        }
        return RevisionComparison(base: RevisionIdentity(base), target: RevisionIdentity(target), files: files)
    }

    private func commitID(_ endpoint: RevisionEndpoint) throws -> String {
        switch endpoint {
        case let .commit(revision):
            try git("rev-parse", "--verify", "\(revision)^{commit}")
        case let .mergeBase(first, second):
            try git("merge-base", first, second)
        case .index, .workingTree:
            throw CocoaError(.featureUnsupported)
        }
    }

    /// Runs git in the repository and returns its standard output, trimmed unless `trimming` is false.
    @discardableResult
    func git(_ arguments: String..., trimming: Bool = true) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", url.path] + arguments
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let message = String(bytes: error.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "?"
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "ConflictScratchRepository",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")): \(message)"]
            )
        }
        let text = String(bytes: data, encoding: .utf8) ?? ""
        return trimming ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
    }
}
