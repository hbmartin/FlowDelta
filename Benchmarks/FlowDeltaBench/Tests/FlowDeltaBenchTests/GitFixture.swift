@testable import FlowDeltaBenchKit
import Foundation

/// Builds small git repositories for tests, isolated from the user's git configuration.
enum GitFixture {
    struct Pair {
        let first: String
        let second: String
    }

    /// A repository with a base commit and two commits that change different Swift files.
    static func tangleRepository(at directory: TemporaryDirectory) throws -> Pair {
        try git(["init", "-q", "-b", "main"], in: directory)
        _ = try directory.write("""
        func alpha(_ value: Int) -> Int {
            if value > 0 {
                return value * 2
            }
            return 0
        }
        """, to: "Sources/Alpha.swift")
        _ = try directory.write("""
        func beta(_ text: String) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            return trimmed.uppercased()
        }
        """, to: "Sources/Beta.swift")
        try commit("Base", in: directory)

        _ = try directory.write("""
        func alpha(_ value: Int) -> Int {
            if value >= 0 {
                return value * 3
            }
            return 0
        }
        """, to: "Sources/Alpha.swift")
        let first = try commit("Change alpha", in: directory)

        _ = try directory.write("""
        func beta(_ text: String) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.lowercased()
        }
        """, to: "Sources/Beta.swift")
        let second = try commit("Change beta", in: directory)
        return Pair(first: first, second: second)
    }

    /// A repository whose second commit renames `area` to `surface` and adds a `scale` parameter to `perimeter`,
    /// returning that commit.
    static func pythonRefactoringRepository(at directory: TemporaryDirectory) throws -> String {
        try git(["init", "-q", "-b", "main"], in: directory)
        _ = try directory.write("""
        def area(width, height):
            product = width * height
            return product


        def perimeter(width, height):
            total = 2 * (width + height)
            return total


        def describe(width, height):
            return "%d by %d" % (width, height)
        """, to: "shapes.py")
        try commit("Base", in: directory)
        _ = try directory.write("""
        def surface(width, height):
            product = width * height
            return product


        def perimeter(width, height, scale):
            total = 2 * (width + height) * scale
            return total


        def describe(width, height):
            return "%d x %d" % (width, height)
        """, to: "shapes.py")
        return try commit("Refactor shapes", in: directory)
    }

    @discardableResult
    static func commit(_ message: String, in directory: TemporaryDirectory) throws -> String {
        try git(["add", "-A"], in: directory)
        try git(["commit", "-q", "-m", message], in: directory)
        return try git(["rev-parse", "HEAD"], in: directory).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    static func git(_ arguments: [String], in directory: TemporaryDirectory) throws -> String {
        let git = try XCTUnwrapTool("git")
        let configuration = [
            "-c", "user.name=Bench Test", "-c", "user.email=bench@example.com", "-c", "commit.gpgsign=false",
            "-c", "core.hooksPath=/dev/null", "-c", "init.defaultBranch=main"
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        let result = try ProcessRunner.run(
            git,
            configuration + ["-C", directory.url.path] + arguments,
            environment: environment
        )
        guard result.status == 0 else {
            throw FetchError.toolFailed(tool: "git", status: result.status, message: result.standardErrorText)
        }
        return result.standardOutputText
    }
}
