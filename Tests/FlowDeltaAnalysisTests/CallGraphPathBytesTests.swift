@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Git tells two spellings of one name apart, as a precomposed and a decomposed é, though Swift takes them for one
/// string. Call resolution tells their files and folders apart too.
final class CallGraphPathBytesTests: XCTestCase {
    private let decomposed = "cafe\u{301}"
    private let precomposed = "caf\u{e9}"

    /// Each spelling of a path is a file of its own, which the report keeps with its own changes and deltas,
    /// rather than a repeat of the other spelling's file.
    func testEachSpellingOfAPathIsAFileOfItsOwn() throws {
        let report = try analyze([
            (
                "\(decomposed)/a.go",
                "package cafe\nfunc A() {}\n",
                "package cafe\nfunc A() { println(1) }\n",
                "example.com/cafe"
            ),
            ("\(precomposed)/a.go", "package other\nfunc B() {}\n", "package other\nfunc B() { println(2) }\n", nil)
        ])

        XCTAssertEqual(report.files.map { label($0.comparison.new?.path) }, ["decomposed/a.go", "precomposed/a.go"])
        XCTAssertEqual(
            report.files.map { file in file.entityChanges.map { "\($0.new?.name ?? "-")@\(label($0.new?.path))" } },
            [["A@decomposed/a.go"], ["B@precomposed/a.go"]]
        )
        XCTAssertEqual(report.files.map(\.functionDeltas.count), [1, 1])
    }

    /// A package-qualified call reaches the function in the file of the imported package, and not a function of the
    /// same name in the file at the other spelling of its path, which is outside every module.
    func testAPackageCallReachesOnlyTheFileOfTheImportedPackage() throws {
        let report = try analyze([
            (
                "\(decomposed)/a.go",
                "package cafe\nfunc A() {}\n",
                "package cafe\nfunc A() { println(1) }\n",
                "example.com/cafe"
            ),
            ("\(precomposed)/a.go", "package other\nfunc A() {}\n", "package other\nfunc A() { println(2) }\n", nil),
            (
                "main.go",
                "package main\nfunc Run() {}\n",
                "package main\nimport \"example.com/cafe\"\nfunc Run() { cafe.A() }\n",
                nil
            )
        ])

        XCTAssertEqual(edges(in: report, from: "Run"), ["Run@main.go -> A@decomposed/a.go direct"])
    }

    /// An unqualified call reaches a function of the caller's own package only, whose folder is spelled as the
    /// caller's, though the folder spelled the other way holds a package of the same name.
    func testABareCallReachesOnlyTheCallersSpellingOfItsFolder() throws {
        let report = try analyze([
            (
                "\(decomposed)/helper.go",
                "package cafe\nfunc Helper() {}\n",
                "package cafe\nfunc Helper() { println(1) }\n",
                "example.com/cafe"
            ),
            (
                "\(precomposed)/other.go",
                "package cafe\nfunc Helper() {}\n",
                "package cafe\nfunc Helper() { println(2) }\n",
                "example.com/other/cafe"
            ),
            (
                "\(decomposed)/run.go",
                "package cafe\nfunc Run() {}\n",
                "package cafe\nfunc Run() { Helper() }\n",
                "example.com/cafe"
            )
        ])

        XCTAssertEqual(edges(in: report, from: "Run"), ["Run@decomposed/run.go -> Helper@decomposed/helper.go direct"])
    }

    /// A function stays a function of its own file, though the file at the other spelling of its path declares a
    /// function around the same offsets, so a call by its package still reaches it.
    func testAFunctionIsNotTakenForALocalOfTheOtherSpellingsFunction() throws {
        let outer = "package cafe\nfunc Outer() {\n\tprintln(\"a body longer than the other file\")\n}\n"
        let report = try analyze([
            (
                "\(decomposed)/a.go",
                outer,
                outer.replacingOccurrences(of: "longer", with: "much longer"),
                "example.com/cafe"
            ),
            (
                "\(precomposed)/a.go",
                "package other\n\nfunc Inner() {}\n",
                "package other\n\nfunc Inner() { println(2) }\n",
                "example.com/other"
            ),
            (
                "main.go",
                "package main\nfunc Run() {}\n",
                "package main\nimport \"example.com/other\"\nfunc Run() { other.Inner() }\n",
                nil
            )
        ])

        XCTAssertEqual(edges(in: report, from: "Run"), ["Run@main.go -> Inner@precomposed/a.go direct"])
    }

    // MARK: Support

    /// The analyzed report of Go files that change between a base and a target, each with its package's import path.
    private func analyze(
        _ files: [(path: String, old: String, new: String, importPath: String?)]
    ) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: base,
            target: target,
            files: files.map { file in
                FileComparison(
                    old: SourceSnapshot(
                        path: file.path,
                        revision: base,
                        language: .go,
                        text: file.old,
                        goPackageImportPath: file.importPath
                    ),
                    new: SourceSnapshot(
                        path: file.path,
                        revision: target,
                        language: .go,
                        text: file.new,
                        goPackageImportPath: file.importPath
                    )
                )
            }
        ))
    }

    /// The edges from the caller with the short name, as `name@path -> name@path resolution`, where a path names the
    /// spelling of its folder as `decomposed` or `precomposed`.
    private func edges(in report: RevisionFlowDeltaReport, from caller: String) -> [String] {
        guard let graph = report.callGraph else { return [] }
        let nodes = Dictionary(graph.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func name(_ id: StableID) -> String {
            String(nodes[id]?.name.prefix { $0 != "(" } ?? "<missing>")
        }
        func describe(_ id: StableID) -> String {
            "\(name(id))@\(label(nodes[id]?.path))"
        }
        return graph.edges.filter { name($0.caller) == caller }
            .map { "\(describe($0.caller)) -> \(describe($0.callee)) \($0.resolution?.rawValue ?? "-")" }
            .sorted()
    }

    private func label(_ path: String?) -> String {
        guard let path else { return "<none>" }
        for (spelling, word) in [(decomposed, "decomposed"), (precomposed, "precomposed")]
            where path.utf8.starts(with: spelling.utf8)
        {
            return word + (String(bytes: path.utf8.dropFirst(spelling.utf8.count), encoding: .utf8) ?? path)
        }
        return path
    }
}
