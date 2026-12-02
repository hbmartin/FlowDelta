import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaMatch
import Foundation
import XCTest

/// The order a comparison presents its files, and a file presents its entities, must not change the analysis.
/// Shuffles use a seeded generator so a failure repeats. One process shares one hash seed, so these tests catch
/// order dependence but not hash-seed dependence; `scripts/check_determinism.sh` compares separate processes.
final class DeterminismTests: XCTestCase {
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    /// `RevisionComparison` sorts its files today; this keeps the whole report stable if that ever changes.
    func testShuffledFileOrderGivesIdenticalJSON() throws {
        let files = try Self.files()
        let report = try analyze(files)
        let baseline = try Self.encoder.encode(report)
        var generator = SplitMix64(seed: 0xD37E_2814)

        XCTAssertEqual(Set(report.files.map(\.comparison.language)), Set(SourceLanguage.allCases))
        for kind in [EntityChangeKind.added, .removed, .modified, .moved, .unchanged] {
            XCTAssertTrue(report.entityChanges.contains { $0.kind == kind }, "\(kind)")
        }
        for _ in 0 ..< 6 {
            let shuffled = files.shuffled(using: &generator)
            XCTAssertEqual(try Self.encoder.encode(analyze(shuffled)), baseline)
        }
    }

    func testUnchangedFilesDoNotChangeTheOtherFilesDeltas() throws {
        let files = try Self.files()
        let paths = Set(files.map(\.path))
        let baseline = try analyze(files)
        var generator = SplitMix64(seed: 0x0F11_1E25)

        // Unrelated files change the size of every hashed collection, and with it any order read from one.
        for count in 1 ... 5 {
            let padded = try analyze((files + Self.fillers(count)).shuffled(using: &generator))
            XCTAssertEqual(
                try Self.encoder.encode(padded.files.filter { paths.contains($0.path) }),
                try Self.encoder.encode(baseline.files)
            )
            XCTAssertEqual(try Self.encoder.encode(padded.concerns), try Self.encoder.encode(baseline.concerns))
        }
    }

    /// The analyzer has no entry point that takes entities, so this runs its stages directly: both the files and
    /// each file's entities reach triage in a shuffled order.
    func testShuffledEntityOrderGivesIdenticalDeltas() throws {
        let analyzer = SourceAnalyzer()
        let analyses = try Self.files().map { file in
            try FileAnalyses(
                old: file.old.map { try analyzer.analyze($0) },
                new: file.new.map { try analyzer.analyze($0) }
            )
        }
        let baseline = try encodedDeltas(analyses)
        var generator = SplitMix64(seed: 0xE771_7135)

        for _ in 0 ..< 6 {
            let shuffled = analyses.shuffled(using: &generator)
            XCTAssertEqual(try encodedDeltas(shuffled) { $0.shuffle(using: &generator) }, baseline)
        }
    }

    // MARK: Helpers

    private func analyze(_ files: [FileComparison]) throws -> RevisionFlowDeltaReport {
        try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            files: files
        ))
    }

    private struct FileAnalyses {
        let old: SourceFileAnalysis?
        let new: SourceFileAnalysis?
    }

    /// Triage and the function deltas the analyzer would build, with each file's entities presented in the order
    /// `shuffle` leaves them.
    private func encodedDeltas(
        _ analyses: [FileAnalyses],
        shuffling shuffle: (inout [SourceEntity]) -> Void = { _ in }
    ) throws -> Data {
        var oldEntities: [SourceEntity] = []
        var newEntities: [SourceEntity] = []
        var graphs: [StableID: ControlFlowGraph] = [:]
        var dataGraphs: [StableID: DataFlowGraph] = [:]
        for analysis in analyses {
            for (side, isOld) in [(analysis.old, true), (analysis.new, false)] {
                guard let side else { continue }
                var entities = side.entities
                shuffle(&entities)
                if isOld {
                    oldEntities += entities
                } else {
                    newEntities += entities
                }
                graphs.merge(side.graphs) { first, _ in first }
                dataGraphs.merge(side.dataGraphs) { first, _ in first }
            }
        }
        let triage = EntityMatcher().triage(old: oldEntities, new: newEntities)
        let deltas = triage.changes.compactMap { change -> FunctionFlowDelta? in
            guard change.kind != .unchanged else { return nil }
            let oldGraph = change.old.flatMap { graphs[$0.id] }
            let newGraph = change.new.flatMap { graphs[$0.id] }
            guard oldGraph != nil || newGraph != nil else { return nil }
            let editScript = change.old.flatMap { old in
                change.new.map { GumTreeMatcher().match(old: old.body, new: $0.body) }
            }
            return MatchedFlowDeltaBuilder().build(
                entityChange: change,
                editScript: editScript,
                oldGraph: oldGraph,
                newGraph: newGraph,
                oldDataGraph: change.old.flatMap { dataGraphs[$0.id] },
                newDataGraph: change.new.flatMap { dataGraphs[$0.id] }
            )
        }
        return try Self.encoder.encode(DeltaSnapshot(changes: triage.changes, deltas: deltas.sorted { $0.id < $1.id }))
    }

    private struct DeltaSnapshot: Encodable {
        let changes: [EntityChange]
        let deltas: [FunctionFlowDelta]
    }

    /// Every synthetic minimality case, plus a function that moves from a removed file to an added one.
    private static func files() throws -> [FileComparison] {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let cases = try MinimalityCorpus.load().filter { $0.definition.source == "synthetic" }
        let moved = """
        func relocated(values: [Int]) -> Int {
            var total = 0
            for value in values where value > 0 {
                total += value
            }
            return total
        }
        """
        let retired = "\n\nfunc retired() -> Int {\n    return 0\n}\n"
        let introduced = "\n\nfunc introduced(limit: Int) -> Int {\n    return limit * 2\n}\n"
        return cases.flatMap(\.comparison.files) + [
            FileComparison(
                old: SourceSnapshot(
                    path: "Sources/Legacy.swift",
                    revision: base,
                    language: .swift,
                    text: moved + retired
                ),
                new: nil
            ),
            FileComparison(
                old: nil,
                new: SourceSnapshot(
                    path: "Sources/Modern.swift",
                    revision: target,
                    language: .swift,
                    text: moved + introduced
                )
            )
        ]
    }

    /// Unchanged files whose functions share names with the comparison's.
    private static func fillers(_ count: Int) -> [FileComparison] {
        (0 ..< count).map { index in
            let text = """
            func summarize(values: [Int], limit: Int) -> String {
                return String(values.count + limit + \(index))
            }

            func filler\(index)(value: Int) -> Int {
                if value > \(index) {
                    return value
                }
                return \(index)
            }
            """
            let path = "Sources/Filler\(index).swift"
            return FileComparison(
                old: SourceSnapshot(path: path, revision: RevisionIdentity("base"), language: .swift, text: text),
                new: SourceSnapshot(path: path, revision: RevisionIdentity("target"), language: .swift, text: text)
            )
        }
    }
}
