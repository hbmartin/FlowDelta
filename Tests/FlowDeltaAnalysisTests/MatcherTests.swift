import FlowDeltaCore
import FlowDeltaMatch
import FlowDeltaParse
import XCTest

final class MatcherTests: XCTestCase {
    private let parser = SwiftSyntaxParser()
    private let extractor = SwiftEntityExtractor()

    func testEntityMatcherUsesExactNameForEditedBody() throws {
        let old = try entities("func calculate(_ value: Int) -> Int { value + 1 }")
        let new = try entities("func calculate(_ value: Int) -> Int { value + 2 }")
        let triage = EntityMatcher().triage(old: old, new: new)

        XCTAssertEqual(triage.matches.count, 1)
        XCTAssertEqual(triage.matches[0].confidence.tier, .exactName)
        XCTAssertEqual(triage.changes[0].kind, .modified)
    }

    func testEntityMatcherUsesStructuralHashForRename() throws {
        let old = try entities("func before(_ value: Int) -> Int { value * 2 }")
        let new = try entities("func after(_ value: Int) -> Int { value * 2 }")
        let triage = EntityMatcher().triage(old: old, new: new)

        XCTAssertEqual(triage.matches.count, 1)
        XCTAssertEqual(triage.matches[0].confidence.tier, .structuralHash)
        XCTAssertEqual(triage.changes[0].kind, .renamed)
    }

    func testEntityMatcherUsesFuzzyTokensForRenameAndEdit() throws {
        let old = try entities("func before(_ value: Int) -> Int { let doubled = value * 2; return doubled }")
        let new =
            try entities("func after(_ value: Int) -> Int { let doubled = value * 2; audit(doubled); return doubled }")
        let triage = EntityMatcher().triage(old: old, new: new)

        XCTAssertEqual(triage.matches.count, 1)
        XCTAssertEqual(triage.matches[0].confidence.tier, .fuzzyTokens)
        XCTAssertEqual(triage.changes[0].kind, .renamed)
    }

    func testDuplicateGroupsLargerThanTheAssignmentLimitPairInSourceOrder() throws {
        func source(_ count: Int) -> String {
            (0 ..< count).map { "extension Cache {\n    func entry\($0)() -> Int { \($0) }\n}" }.joined(separator: "\n")
        }
        let old = try entities(source(70))
        let new = try entities("// Shifted by one line.\n" + source(71))
        let triage = EntityMatcher().triage(old: old.reversed(), new: new.reversed())
        let extensions = triage.matches.filter { $0.old.kind == .typeExtension }

        XCTAssertEqual(extensions.count, 70)
        XCTAssertTrue(extensions.allSatisfy { $0.new.range.start.line == $0.old.range.start.line + 1 })
        XCTAssertEqual(triage.changes.filter { $0.kind == .added }.map { $0.new?.kind }, [.typeExtension, .method])
        XCTAssertEqual(EntityMatcher().triage(old: old, new: new), triage)
    }

    func testGumTreeProducesUpdateAndInsertOperations() throws {
        let old = try XCTUnwrap(try entities("func value() -> Int { return 1 }").first)
        let new = try XCTUnwrap(try entities("func value() -> Int { audit(); return 2 }").first)
        let script = GumTreeMatcher().match(old: old.body, new: new.body)
        let kinds = Set(script.operations.map(\.kind))

        XCTAssertFalse(script.mappings.isEmpty)
        XCTAssertTrue(kinds.contains(.insert))
        XCTAssertTrue(kinds.contains(.update))
        XCTAssertTrue(script.mappings.allSatisfy { $0.confidence.tier == .gumTree })
    }

    func testParserProducesUniqueSyntaxIDsForProductionSource() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = repository.appendingPathComponent("Sources/FlowDeltaUI/FlowDeltaReviewView.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let tree = try parser.parse(snapshot(source, path: "Sources/FlowDeltaUI/FlowDeltaReviewView.swift"))
        let ids = tree.root.descendants.map(\.id)

        XCTAssertEqual(ids.count, Set(ids).count)
        _ = GumTreeMatcher().match(old: tree.root, new: tree.root)
    }

    private func entities(_ source: String) throws -> [SourceEntity] {
        let tree = try parser.parse(snapshot(source))
        return extractor.entities(in: tree)
    }
}
