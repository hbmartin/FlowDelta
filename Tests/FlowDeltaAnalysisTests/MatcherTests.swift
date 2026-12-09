import FlowDeltaCore
@testable import FlowDeltaMatch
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

    func testLargeAmbiguousAssignmentSkipsForbiddenPairsInSourceOrder() {
        let size = EntityMatcher.Run.assignmentLimit + 2
        var weights = Array(repeating: [Double?](repeating: 0.5, count: size), count: size)
        weights[1][1] = nil

        let pairs = EntityMatcher.Run.assign(weights)

        XCTAssertEqual(pairs.map(\.row), Array(0 ..< size))
        XCTAssertEqual(pairs.map(\.column), [0, 2, 1] + Array(3 ..< size))
    }

    func testFuzzyTokensKeepAMutualBestMatchOverAHigherTotal() {
        // A–X 0.95, A–Y 0.85, B–X 0.85 and B–Y 0.75: pairing A–Y and B–X sums higher but loses the clear A–X rename.
        let shared = (1 ... 20).map { "a\($0)" }
        let oldA = Self.entity("alpha", tokens: shared)
        let oldB = Self.entity("beta", tokens: Array(shared[2 ..< 19]) + ["b1", "b2", "b3"])
        let newX = Self.entity("gamma", tokens: Array(shared[0 ..< 19]) + ["x1"])
        let newY = Self.entity("delta", tokens: Array(shared[0 ..< 17]) + ["y1", "y2", "y3"])
        let triage = EntityMatcher().triage(old: [oldA, oldB], new: [newX, newY])

        XCTAssertEqual(triage.matches.map { [$0.old.name, $0.new.name] }, [["alpha", "gamma"]])
        XCTAssertEqual(triage.matches.first?.confidence.tier, .fuzzyTokens)
        XCTAssertEqual(triage.changes.first { $0.old?.name == "beta" }?.kind, .removed)
        XCTAssertEqual(triage.changes.first { $0.new?.name == "delta" }?.kind, .added)
    }

    func testAnUnrelatedOverloadIsNotASignatureChange() throws {
        let old = try entities("""
        struct Loader {
            func load(from url: URL) -> Data? {
                let request = URLRequest(url: url)
                return session.fetch(request)
            }
        }
        """)
        let new = try entities("""
        struct Loader {
            func load(_ data: Data) {
                cache.store(data)
                delegate?.didLoad(self)
            }
        }
        """)
        let triage = EntityMatcher().triage(old: old, new: new)
        let loads = triage.changes.filter { ($0.new ?? $0.old)?.name == "load" }
        XCTAssertEqual(loads.map(\.kind).sorted { $0.rawValue < $1.rawValue }, [.added, .removed])

        // New labels on the same body still read as a signature change.
        let relabeled = try entities("""
        struct Loader {
            func load(contentsOf url: URL) -> Data? {
                let request = URLRequest(url: url)
                return session.fetch(request)
            }
        }
        """)
        let change = EntityMatcher().triage(old: old, new: relabeled).changes.first { $0.new?.name == "load" }
        XCTAssertEqual(change?.kind, .modified)
        XCTAssertEqual(change?.confidence?.tier, .signature)
    }

    func testGoGenericReceiversKeepTheirTypeAsContainer() throws {
        let types = "package fixture\n"
            + "type Map[K comparable, V any] struct{}\ntype Cache[K comparable, V any] struct{}\n"
        let old = try goEntities(types + "func (m *Map[K, V]) Get(key K) V { var zero V; return zero }\n")
        let new = try goEntities(types + "func (c *Cache[K, V]) Get(k K) V { var zero V; return zero }\n")
        let oldGet = try XCTUnwrap(old.first { $0.name == "Get" })
        let newGet = try XCTUnwrap(new.first { $0.name == "Get" })

        XCTAssertEqual(oldGet.containerPath, ["Map"])
        XCTAssertEqual(newGet.containerPath, ["Cache"])
        XCTAssertEqual(oldGet.qualifiedName, "*Map[K, V].Get(key K)")
        XCTAssertEqual(newGet.qualifiedName, "*Cache[K, V].Get(k K)")
        let gets = EntityMatcher().triage(old: old, new: new).changes.filter { ($0.new ?? $0.old)?.name == "Get" }
        XCTAssertEqual(gets.map(\.kind).sorted { $0.rawValue < $1.rawValue }, [.added, .removed])

        // A report made before 0.4 derives the container from the qualified name, past dotted type arguments.
        let legacy = SourceEntity(
            id: oldGet.id,
            kind: oldGet.kind,
            name: oldGet.name,
            qualifiedName: "*Map[K, pkg.V].Get(key K)",
            path: oldGet.path,
            range: oldGet.range,
            body: oldGet.body
        )
        XCTAssertEqual(legacy.resolvedContainerPath, ["Map"])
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

    private func goEntities(_ source: String) throws -> [SourceEntity] {
        let snapshot = SourceSnapshot(path: "cache.go", revision: RevisionIdentity("r"), language: .go, text: source)
        return try SourceEntityExtractor().entities(in: SourceSyntaxParser().parse(snapshot))
    }

    /// A top-level function whose body is exactly `tokens`, so its Dice coefficients are known.
    private static func entity(_ name: String, tokens: [String]) -> SourceEntity {
        let location = SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
        let range = SourceRange(start: location, end: location)
        let leaves = tokens.enumerated().map { index, token in
            SyntaxNode(id: StableID(rawValue: "\(name)-\(index)"), kind: "identifier", range: range, text: token)
        }
        return SourceEntity(
            id: StableID(rawValue: name),
            kind: .function,
            name: name,
            qualifiedName: "\(name)()",
            path: "Tokens.swift",
            range: range,
            body: SyntaxNode(
                id: StableID(rawValue: "\(name)-body"),
                kind: "block",
                range: range,
                text: "",
                children: leaves
            ),
            containerPath: []
        )
    }
}
