import FlowDeltaAnalysis
import FlowDeltaCore
import Foundation
import XCTest

/// Pins what a minimal flow delta looks like for real and synthetic changes. A case that lists pending units logs
/// how it still differs; once it passes, it fails until the pending list is cleared.
final class DeltaMinimalityTests: XCTestCase {
    private static let knownUnits: Set<String> = ["A2", "A5", "A6", "A7", "A8"]

    func testCorpusIsWellFormed() throws {
        let cases = try MinimalityCorpus.load()
        let noiseLevels = Set(FlowNoiseLevel.allCases.map(MinimalityEvaluator.name(of:)))

        XCTAssertGreaterThanOrEqual(cases.count, 28)
        XCTAssertEqual(Set(cases.map(\.definition.id)).count, cases.count)
        XCTAssertEqual(Set(cases.map(\.definition.language)), Set(SourceLanguage.allCases))
        for loaded in cases {
            let definition = loaded.definition
            let id = definition.id
            XCTAssertEqual(id, loaded.directoryName)
            XCTAssertEqual(SourceLanguage(path: definition.path), definition.language, id)
            XCTAssertNotNil(loaded.oldText, id)
            XCTAssertNotNil(loaded.newText, id)
            XCTAssertFalse(definition.summary.isEmpty, id)
            XCTAssertTrue(definition.source == "synthetic" || definition.source.count == 7, id)
            XCTAssertTrue(Set(definition.pending).isSubset(of: Self.knownUnits), "\(id): \(definition.pending)")
            XCTAssertEqual(definition.pending, definition.pending.sorted(), id)
            XCTAssertFalse(definition.entities.isEmpty && definition.functions.isEmpty, id)
            for level in definition.functions.compactMap(\.noiseLevel) {
                XCTAssertTrue(noiseLevels.contains(level), "\(id): \(level)")
            }
        }
    }

    func testEveryCaseHasAMinimalDelta() throws {
        var pending: [String] = []
        for loaded in try MinimalityCorpus.load() {
            let definition = loaded.definition
            let report = try FlowDeltaAnalyzer().analyze(loaded.comparison)
            let diff = MinimalityEvaluator.evaluate(definition, report: report)
            switch MinimalityEvaluator.verdict(for: definition, diff: diff) {
            case .pass:
                break
            case let .pending(lines):
                let units = definition.pending.joined(separator: ", ")
                let counts = "\(diff.spurious.count) spurious, \(diff.missed.count) missed"
                pending.append(([
                    "\(definition.id) (pending \(units)): \(counts)"
                ] + lines.map { "  \($0)" }).joined(separator: "\n"))
            case let .fail(lines):
                for line in lines {
                    XCTFail("\(definition.id): \(line)")
                }
            }
        }
        if !pending.isEmpty {
            print("Delta-minimality cases still pending:\n" + pending.joined(separator: "\n"))
        }
    }

    // MARK: Harness

    func testEvaluatorCountsSpuriousAndMissedNodes() throws {
        let definition = try decodeCase(functions: """
        [{ "name": "scale", "nodes": { "added": ["ghost()"], "modified": ["return value * 3"] },
           "classifications": ["loopChanged"], "noiseLevel": "rewrite", "concern": "refactoring" }]
        """)
        let report = try FlowDeltaAnalyzer().analyze(comparison(
            old: "def scale(value):\n    return value * 2\n",
            new: "def scale(value):\n    return value * 4\n"
        ))
        let diff = MinimalityEvaluator.evaluate(definition, report: report)

        XCTAssertEqual(diff.entities, [])
        XCTAssertEqual(diff.spurious, ["scale: modified \"return value * 4\""])
        XCTAssertEqual(diff.missed, [
            "scale: added \"ghost()\"",
            "scale: modified \"return value * 3\"",
            "scale: classification loopChanged",
            "scale: noiseLevel rewrite (actual none)",
            "scale: concern refactoring (actual behavioral)"
        ])
    }

    func testEvaluatorMatchesPrefixesAndEntityNames() throws {
        let definition = try decodeCase(
            entities: """
            [{ "name": "scale", "change": "modified", "tier": "exactName" },
             { "name": "missing", "change": "added" }]
            """,
            functions: """
            [{ "name": "scale(value)", "nodes": { "modified": ["return value…"] }, "classifications": [],
               "noiseLevel": null }]
            """
        )
        let report = try FlowDeltaAnalyzer().analyze(comparison(
            old: "def scale(value):\n    return value * 2\n",
            new: "def scale(value):\n    return value   *   4\n"
        ))
        let diff = MinimalityEvaluator.evaluate(definition, report: report)

        XCTAssertEqual(diff.entities, ["missing expected added/–, found nothing"])
        XCTAssertEqual(diff.spurious, [])
        XCTAssertEqual(diff.missed, [])
    }

    func testPendingCasesLogUntilTheyPass() throws {
        let pending = try decodeCase(pending: ["A8"])
        let current = try decodeCase()
        let entityPending = try decodeCase(pending: ["A2"])
        let nodes = MinimalityDiff(spurious: ["f: added \"x\""])
        let entities = MinimalityDiff(entities: ["f expected modified/signature, found removed/–"])

        XCTAssertEqual(MinimalityEvaluator.verdict(for: current, diff: MinimalityDiff()), .pass)
        XCTAssertEqual(MinimalityEvaluator.verdict(for: current, diff: nodes), .fail(["spurious: f: added \"x\""]))
        XCTAssertEqual(MinimalityEvaluator.verdict(for: pending, diff: nodes), .pending(["spurious: f: added \"x\""]))
        XCTAssertEqual(
            MinimalityEvaluator.verdict(for: pending, diff: MinimalityDiff()),
            .fail(["case probe passes; remove pending"])
        )
        XCTAssertEqual(
            MinimalityEvaluator.verdict(for: pending, diff: entities),
            .fail(["entity: f expected modified/signature, found removed/–"])
        )
        XCTAssertEqual(
            MinimalityEvaluator.verdict(for: entityPending, diff: entities),
            .pending(["entity: f expected modified/signature, found removed/–"])
        )
    }

    func testSelectorsNameSwiftOverloads() {
        XCTAssertEqual(
            MinimalityEvaluator.selector(of: "Provider.init(executableURL: URL,environment: [String: String]?)"),
            "Provider.init(executableURL:environment:)"
        )
        XCTAssertEqual(
            MinimalityEvaluator.selector(of: "Type.run(_ body: (Int) -> Void,into result: inout [Int])"),
            "Type.run(_:into:)"
        )
        XCTAssertEqual(MinimalityEvaluator.selector(of: "Type.reset()"), "Type.reset()")
        XCTAssertNil(MinimalityEvaluator.selector(of: "Type"))
        XCTAssertEqual(MinimalityEvaluator.collapsed("  a(\n    b,\tc )  "), "a( b, c )")
        XCTAssertTrue(MinimalityEvaluator.matches("let caseNode = …", "let caseNode = try sourceNode(branch)"))
        XCTAssertFalse(MinimalityEvaluator.matches("let caseNode", "let caseNode = try sourceNode(branch)"))
    }

    private func decodeCase(
        pending: [String] = [],
        entities: String = "[]",
        functions: String = "[]"
    ) throws -> MinimalityCase {
        let units = "[" + pending.map { "\"\($0)\"" }.joined(separator: ", ") + "]"
        let json = """
        { "id": "probe", "language": "python", "path": "scale.py", "summary": "probe", "source": "synthetic",
          "pending": \(units), "entities": \(entities), "functions": \(functions) }
        """
        return try JSONDecoder().decode(MinimalityCase.self, from: Data(json.utf8))
    }

    private func comparison(old: String, new: String) -> RevisionComparison {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return RevisionComparison(base: base, target: target, files: [FileComparison(
            old: SourceSnapshot(path: "scale.py", revision: base, language: .python, text: old),
            new: SourceSnapshot(path: "scale.py", revision: target, language: .python, text: new)
        )])
    }
}
