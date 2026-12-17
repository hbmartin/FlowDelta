@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// The two spellings of the folder `café` that git tells apart, though Swift takes them for one string: with the
/// accent decomposed, and with it precomposed.
enum PathTwins {
    static let decomposed = "cafe\u{301}"
    static let precomposed = "caf\u{e9}"

    /// The path with its leading folder named by its spelling, as `decomposed/a.go` or `precomposed/a.go`, so that
    /// two spellings of one path read differently in an assertion; any other path as it is.
    static func label(_ path: String?) -> String {
        guard let path else { return "<none>" }
        for (spelling, word) in [(decomposed, "decomposed"), (precomposed, "precomposed")]
            where path.utf8.starts(with: spelling.utf8)
        {
            return word + (String(bytes: path.utf8.dropFirst(spelling.utf8.count), encoding: .utf8) ?? path)
        }
        return path
    }

    /// The analyzed report of files that change between a base and a target, each with its path on either side and
    /// its text there. A path's language comes from its extension.
    static func analyze(
        _ files: [(old: (path: String, text: String)?, new: (path: String, text: String)?)]
    ) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        func snapshot(_ side: (path: String, text: String)?, _ revision: RevisionIdentity) throws -> SourceSnapshot? {
            guard let side else { return nil }
            let language = try XCTUnwrap(SourceLanguage(path: side.path), side.path)
            return SourceSnapshot(path: side.path, revision: revision, language: language, text: side.text)
        }
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: base,
            target: target,
            files: files.map { file in
                try FileComparison(old: snapshot(file.old, base), new: snapshot(file.new, target))
            }
        ))
    }

    /// The analyzed report of files that keep their paths and change their text.
    static func analyze(_ files: [(path: String, old: String, new: String)]) throws -> RevisionFlowDeltaReport {
        try analyze(files.map { ((path: $0.path, text: $0.old), (path: $0.path, text: $0.new)) })
    }

    /// The edges from the caller with the short name, as `name@path -> name@path resolution`, with paths labeled.
    static func edges(in report: RevisionFlowDeltaReport, from caller: String) -> [String] {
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

    /// Each file's entity changes, as `kind name@old path -> new path`, with paths labeled.
    static func changes(in report: RevisionFlowDeltaReport) -> [[String]] {
        report.files.map { file in
            file.entityChanges.map { change in
                let name = (change.new ?? change.old).map { String($0.name) } ?? "-"
                return "\(change.kind.rawValue) \(name)@\(label(change.old?.path)) -> \(label(change.new?.path))"
            }
        }
    }
}

/// Each spelling of a path is a file of its own wherever FlowDelta pairs, keys, groups or plans by path: two files
/// whose paths differ only in how an accent is composed never merge into one.
final class PR107PathIdentityTests: XCTestCase {
    private let decomposed = PathTwins.decomposed
    private let precomposed = PathTwins.precomposed

    // MARK: Matching

    /// Each file's function pairs with its own old version, though each new body is the other file's old body, so
    /// both functions change and each has its delta.
    func testSameNamedFunctionsPairWithinTheirOwnFiles() throws {
        let short = "package cafe\nfunc A() {\n\tfirst()\n}\n"
        let long = "package cafe\nfunc A() {\n\tfor i := 0; i < 3; i++ {\n\t\tsecond(i)\n\t}\n}\n"
        let report = try PathTwins.analyze([
            ("\(decomposed)/a.go", short, long),
            ("\(precomposed)/a.go", long, short)
        ])

        XCTAssertEqual(PathTwins.changes(in: report), [
            ["modified A@decomposed/a.go -> decomposed/a.go"],
            ["modified A@precomposed/a.go -> precomposed/a.go"]
        ])
        XCTAssertEqual(report.files.map(\.functionDeltas.count), [1, 1])
    }

    /// A function whose parameters change pairs with its own file's old version, not the other file's.
    func testSignatureChangesPairWithinTheirOwnFiles() throws {
        let report = try PathTwins.analyze([
            (
                "\(decomposed)/a.go",
                "package cafe\nfunc A(x int) {\n\tfirst(x)\n}\n",
                "package cafe\nfunc A(x int, y int) {\n\tsecond(x, y)\n}\n"
            ),
            (
                "\(precomposed)/a.go",
                "package cafe\nfunc A(x int) {\n\tsecond(x, y)\n}\n",
                "package cafe\nfunc A(x int, y int) {\n\tfirst(x)\n}\n"
            )
        ])

        XCTAssertEqual(PathTwins.changes(in: report), [
            ["modified A@decomposed/a.go -> decomposed/a.go"],
            ["modified A@precomposed/a.go -> precomposed/a.go"]
        ])
    }

    /// A file renamed from one spelling of its folder to the other moves its functions.
    func testAFunctionMovesBetweenTheSpellingsOfItsFolder() throws {
        let text = "package cafe\nfunc A() {\n\tfirst()\n}\n"
        let report = try PathTwins.analyze([
            ((path: "\(precomposed)/a.go", text: text), (path: "\(decomposed)/a.go", text: text))
        ])

        XCTAssertEqual(PathTwins.changes(in: report), [["moved A@precomposed/a.go -> decomposed/a.go"]])
    }

    // MARK: Script modules

    /// A namespace import that spells the module's folder one way reaches the function of the file spelled that way,
    /// though the file spelled the other way exports a function of the same name.
    func testANamespaceImportReachesTheFileItSpells() throws {
        let report = try PathTwins.analyze([
            ("\(decomposed)/helper.js", "export function A() {}\n", "export function A() { return 1 }\n"),
            ("\(precomposed)/helper.js", "export function A() {}\n", "export function A() { return 2 }\n"),
            (
                "main.js",
                "function Run() {}\n",
                "import * as helper from './\(decomposed)/helper.js'\nfunction Run() { helper.A() }\n"
            )
        ])

        XCTAssertEqual(PathTwins.edges(in: report, from: "Run"), ["Run@main.js -> A@decomposed/helper.js direct"])
    }

    /// `require` of the file spelled one way reads that file's exports at that file's offsets, not the other file's
    /// export of the same name, whose offset in the required file is a function it does not export.
    func testARequireReadsTheExportsOfTheFileItSpells() throws {
        let report = try PathTwins.analyze([
            (
                "\(decomposed)/helper.js",
                "function A() {}\nmodule.exports.A = A\n",
                "function A() { return 1 }\nmodule.exports.A = A\n"
            ),
            (
                "\(precomposed)/helper.js",
                "function wrong() {}\nfunction A() {}\nmodule.exports.A = A\n",
                "function wrong() {}\nfunction A() { return 2 }\nmodule.exports.A = A\n"
            ),
            (
                "main.js",
                "function Run() {}\n",
                "const pre = require('./\(precomposed)/helper.js')\n"
                    + "const de = require('./\(decomposed)/helper.js')\n"
                    + "function Run() { pre.A(); de.A() }\n"
            )
        ])

        XCTAssertEqual(PathTwins.edges(in: report, from: "Run"), [
            "Run@main.js -> A@decomposed/helper.js direct",
            "Run@main.js -> A@precomposed/helper.js direct"
        ])
    }

    // MARK: Members

    /// A method stays a member of its type, though a function of the file at the other spelling of its path spans
    /// its offsets, so a call through a value of the type reaches it.
    func testAMethodIsNotTakenForALocalOfTheOtherSpellingsFunction() throws {
        let outer = "package cafe\n\nfunc Outer() {\n\tprintln(\"a body longer than the other file's whole text\")\n}\n"
        let counter = "package cafe\ntype Counter struct{}\nfunc (c Counter) Value() int { return 1 }\n"
        let report = try PathTwins.analyze([
            ("\(decomposed)/a.go", outer, outer.replacingOccurrences(of: "longer", with: "much longer")),
            ("\(precomposed)/a.go", counter, counter.replacingOccurrences(of: "return 1", with: "return 2")),
            (
                "\(precomposed)/run.go",
                "package cafe\nfunc Run(c Counter) {}\n",
                "package cafe\nfunc Run(c Counter) { c.Value() }\n"
            )
        ])

        XCTAssertEqual(
            PathTwins.edges(in: report, from: "Run"),
            ["Run@precomposed/run.go -> Counter.Value@precomposed/a.go receiver"]
        )
    }

    // MARK: Failed files

    /// A file that fails leaves the file at the other spelling of its path analyzed: its change keeps its node in the
    /// call graph and its concern, and its stack slice is not unanalyzed.
    func testAFailedFileLeavesItsTwinAnalyzed() throws {
        let report = try failedTwinReport()

        XCTAssertEqual(report.files.map { $0.diagnostics.map(\.code) }, [[.resourceLimit], []])
        XCTAssertEqual(report.files.map(\.functionDeltas.count), [0, 1])
        XCTAssertEqual(report.callGraph?.nodes.map { "\($0.name)@\(PathTwins.label($0.path))" }, [
            "healthy()@precomposed/A.swift"
        ])
        let healthy = try XCTUnwrap(report.files.last?.entityChanges.first?.entityID)
        XCTAssertEqual(report.concerns?.map(\.memberIDs), [[healthy]])
        XCTAssertEqual(try HeuristicConcernGrouper().regroupedConcerns(for: report), report.concerns)
        let slices = FlowStackPlanner.plan(report).slices.map { slice in
            "\(slice.isUnanalyzed == true ? "unanalyzed" : slice.kind.rawValue) \(slice.members.map(\.qualifiedName))"
        }
        XCTAssertEqual(slices.sorted(), ["behavioral [\"healthy()\"]", "unanalyzed []"])
    }

    // MARK: Concerns and stacks

    /// Edits to two types of one name, in the files at the two spellings of a path, are separate concerns.
    func testTwinFilesTypesOfOneNameAreSeparateConcerns() throws {
        let report = try PathTwins.analyze([
            (
                "\(decomposed)/a.go",
                "package cafe\ntype Counter struct{}\nfunc (c Counter) Inc() int { return 1 }\n",
                "package cafe\ntype Counter struct{}\nfunc (c Counter) Inc() int { return 2 }\n"
            ),
            (
                "\(precomposed)/a.go",
                "package other\ntype Counter struct{}\nfunc (c Counter) Dec() int { return 1 }\n",
                "package other\ntype Counter struct{}\nfunc (c Counter) Dec() int { return 2 }\n"
            )
        ])

        let concerns = try XCTUnwrap(report.concerns)
        XCTAssertEqual(concerns.count, 2, "\(concerns)")
        XCTAssertEqual(concerns.flatMap(\.links).map(\.reason), [])
    }

    /// Each twin file goes with the slice of its own changes.
    func testEachTwinFileLandsWithItsOwnSlice() throws {
        let report = try PathTwins.analyze([
            ("\(decomposed)/a.go", "package cafe\nfunc A() {}\n", "package cafe\nfunc A() { println(1) }\n"),
            ("\(precomposed)/a.go", "package other\nfunc B() {}\n", "package other\nfunc B() { println(2) }\n")
        ])

        let plan = FlowStackPlanner.plan(report)
        XCTAssertEqual(plan.slices.map { $0.members.map(\.qualifiedName) }, [["A()"], ["B()"]])
        XCTAssertEqual(
            plan.slices.map { $0.files.map { PathTwins.label($0.path) } },
            [["decomposed/a.go"], ["precomposed/a.go"]]
        )
        XCTAssertEqual(plan.sharedFiles, [])
    }

    /// The unanalyzed slice of a failed file holds that file alone, and the file at the other spelling of its path
    /// lands with the slice of its own change, in the order of their paths' bytes.
    func testAFailedFilesSliceHoldsOnlyItsOwnFile() throws {
        let plan = try FlowStackPlanner.plan(failedTwinReport())

        XCTAssertEqual(
            plan.slices.map { "\($0.isUnanalyzed == true ? "unanalyzed" : $0.kind.rawValue) \($0.files.map(\.path))" }
                .map { $0.replacingOccurrences(of: "\"", with: "") },
            ["unanalyzed [\(decomposed)/A.swift]", "behavioral [\(precomposed)/A.swift]"]
        )
        XCTAssertEqual(plan.sharedFiles, [])
    }

    // MARK: Interdiffs, conflicts and source marks

    /// Across two iterations that each add a function of one name to the files at both spellings of a path, each
    /// file's function pairs with its own, though one moves past the other's offset.
    func testAnInterdiffPairsEachTwinsFunctionWithItsOwn() async throws {
        let decomposedA = "func A() {\n\tfirst()\n}\n"
        let precomposedA = "func A() {\n\tsecond()\n}\n"
        let iteration = { (padding: String) in
            try PathTwins.analyze([
                ("\(self.decomposed)/a.go", "package cafe\n", "package cafe\n\(padding)" + decomposedA),
                ("\(self.precomposed)/a.go", "package cafe\n", "package cafe\n\n\n\n" + precomposedA)
            ])
        }

        let interdiff = try await FlowInterdiffAnalyzer().interdiff(
            previous: iteration(""),
            current: iteration("\n\n\n\n\n\n")
        )

        XCTAssertEqual(
            interdiff.rows.map { "\($0.marker.rawValue) \($0.qualifiedName)@\(PathTwins.label($0.path))" },
            []
        )
        XCTAssertEqual(interdiff.unchangedCount, 2)
    }

    /// Two branches that edit the files at the two spellings of a path, on the same lines, do not conflict.
    func testEditsToTwinFilesDoNotConflict() throws {
        let base = "package cafe\nfunc A() {\n\tfirst()\n}\n"
        func branch(_ path: String, _ name: String) -> RevisionComparison {
            let target = RevisionIdentity(name)
            return RevisionComparison(base: RevisionIdentity("base"), target: target, files: [
                FileComparison(
                    old: SourceSnapshot(path: path, revision: RevisionIdentity("base"), language: .go, text: base),
                    new: SourceSnapshot(
                        path: path,
                        revision: target,
                        language: .go,
                        text: base.replacingOccurrences(of: "first", with: name)
                    )
                )
            ])
        }

        let preview = try FlowConflictAnalyzer().preview(
            left: branch("\(decomposed)/a.go", "left"),
            right: branch("\(precomposed)/a.go", "right")
        )

        XCTAssertEqual(preview.findings.map(\.prompt), [])
    }

    /// The base side's gutter of a file marks only the functions whose base is in that file, not a function that
    /// moved into it from the file at the other spelling of its path.
    func testAFilesGutterMarksOnlyItsOwnBaseFunctions() throws {
        let moved = "func F(x int) int {\n\tif x > 0 {\n\t\treturn 1\n\t}\n\treturn 0\n}\n"
        let report = try PathTwins.analyze([
            (
                "\(decomposed)/a.go",
                "package cafe\n\n\n\n\n\n\n\n",
                "package cafe\n\n\n\n\n\n\n\n" + moved.replacingOccurrences(of: "return 1", with: "return 2")
            ),
            ("\(precomposed)/a.go", "package cafe\n" + moved, "package cafe\n")
        ])
        let file = try XCTUnwrap(report.files.first)
        XCTAssertEqual(PathTwins.changes(in: report).first, ["moved F@precomposed/a.go -> decomposed/a.go"])
        XCTAssertEqual(file.functionDeltas.count, 1)

        let marks = try XCTUnwrap(FlowSourceMarks(file: file, side: .base))
        XCTAssertEqual(marks.marks, [])
    }

    /// The type parameters in scope in each changed generic function are kept for the files at both spellings of a
    /// path, which concern grouping reads to tell a type parameter from a type.
    func testTwinFilesKeepTheTypeScopesOfTheirFunctions() throws {
        let generic = { (name: String, parameter: String, body: String) in
            "func \(name)<\(parameter)>(_ x: \(parameter)) -> \(parameter) {\n\(body)}\n"
        }
        let report = try PathTwins.analyze([
            (
                "\(decomposed)/A.swift",
                generic("a", "Item", "    x\n"),
                generic("a", "Item", "    print(x)\n    return x\n")
            ),
            (
                "\(precomposed)/A.swift",
                generic("b", "Value", "    x\n"),
                generic("b", "Value", "    print(x)\n    return x\n")
            )
        ])

        let scopes = try XCTUnwrap(report.concernTypeScopes)
        XCTAssertEqual(
            scopes.values.flatMap(\.values).sorted { $0.lexicographicallyPrecedes($1) },
            [["Item"], ["Value"]]
        )
    }

    // MARK: Support

    /// A report of two Swift files at the two spellings of one path: the decomposed one fails on its target side,
    /// where it nests too deeply, and the precomposed one changes `healthy()`.
    private func failedTwinReport() throws -> RevisionFlowDeltaReport {
        let nested = String(repeating: "f(", count: 5000) + "1" + String(repeating: ")", count: 5000)
        return try PathTwins.analyze([
            ("\(decomposed)/A.swift", "func deep() -> Int { 1 }\n", "func deep() -> Int { \(nested) }\n"),
            ("\(precomposed)/A.swift", "func healthy() -> Int { 1 }\n", "func healthy() -> Int { 2 }\n")
        ])
    }
}
