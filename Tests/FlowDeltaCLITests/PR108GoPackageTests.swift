import FlowDeltaCore
import Foundation
import XCTest

/// A follow-up to the review of #108, through the git-backed command: two spellings of one directory name are two Go
/// packages, each with the module its own `go.mod` declares, so a call in one reaches the function of its own package.
final class PR108GoPackageTests: XCTestCase {
    /// `café`, its accent precomposed.
    private static let precomposed = "caf\u{E9}"
    /// `café`, its accent decomposed.
    private static let decomposed = "cafe\u{301}"

    /// Each spelling of `café` held a `go.mod`, declaring `example.com/one` and `example.com/two`, and an `a.go`
    /// whose `A()` changed, and `main.go` began calling `one.A()` from `RunOne()` and `two.A()` from `RunTwo()`. The
    /// provider gave both files the module of whichever it looked up first, so neither import named one package, and
    /// each call went to an external `A`. Each call now reaches the `A()` of the package it imports.
    func testACallReachesTheFunctionOfThePackageOfItsSpelling() throws {
        let fixture = try temporaryGitFixture()
        func files(calling: Bool) -> [(String, String)] {
            let main = "package main\n\nimport (\n\t\"example.com/one\"\n\t\"example.com/two\"\n)\n\n"
                +
                (calling ? "func RunOne() { one.A() }\n\nfunc RunTwo() { two.A() }\n" :
                    "func RunOne() {}\n\nfunc RunTwo() {}\n")
            return [("go.mod", "module example.com/m\n\ngo 1.22\n"), ("main.go", main)]
                + [(Self.precomposed, "one", 1), (Self.decomposed, "two", 2)].flatMap { directory, name, value in
                    [
                        ("\(directory)/go.mod", "module example.com/\(name)\n\ngo 1.22\n"),
                        ("\(directory)/a.go", "package \(name)\n\nfunc A() {\(calling ? " println(\(value)) " : "")}\n")
                    ]
                }
        }
        let base = try commitTree(files(calling: false), in: fixture)
        let target = try commitTree(files(calling: true), in: fixture)

        let graph = try XCTUnwrap(fixture.report([base, target]).callGraph)

        let nodes = Dictionary(graph.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func edges(from caller: String) -> [String] {
            graph.edges.filter { nodes[$0.caller]?.name.hasPrefix(caller + "(") == true }.map { edge in
                let callee = nodes[edge.callee]
                let directory = callee?.path.map { path in
                    path.utf8.starts(with: Self.decomposed.utf8) ? "decomposed" :
                        path.utf8.starts(with: Self.precomposed.utf8) ? "precomposed" : path
                } ?? "external"
                return "\(callee?.name.prefix { $0 != "(" } ?? "?")@\(directory) \(edge.resolution?.rawValue ?? "-")"
            }
        }
        XCTAssertEqual(edges(from: "RunOne"), ["A@precomposed direct"])
        XCTAssertEqual(edges(from: "RunTwo"), ["A@decomposed direct"])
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
        _ = try git(["read-tree", "--empty"], in: fixture)
        _ = try git(["update-index", "-z", "--index-info"], input: entries, in: fixture)
        _ = try git(["commit", "-q", "--allow-empty", "-m", "tree"], in: fixture)
        return try fixture.objectID("HEAD")
    }

    /// Runs git in the fixture with `input` on its standard input, and returns its trimmed standard output.
    private func git(_ arguments: [String], input: Data = Data(), in fixture: GitFixture) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = fixture.directory
        process.environment = fixture.environment
        process.arguments = [
            "-c",
            "user.name=FlowDelta",
            "-c",
            "user.email=test@example.com",
            "-c",
            "commit.gpgsign=false",
            "-c",
            "core.hooksPath=/dev/null"
        ] + arguments
        let (standardInput, output) = (Pipe(), Pipe())
        process.standardInput = standardInput
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let writing = standardInput.fileHandleForWriting
        Thread {
            try? writing.write(contentsOf: input)
            try? writing.close()
        }.start()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(bytes: data, encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "PR108GoPackageTests", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")): \(text)"
            ])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
