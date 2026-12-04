import FlowDeltaCore
import FlowDeltaMatch
import FlowDeltaParse
import XCTest

final class GumTreeMatcherTests: XCTestCase {
    private let parser = SwiftSyntaxParser()
    private let extractor = SwiftEntityExtractor()

    func testCanonicallyEquivalentLiteralTextStillProducesAnUpdate() throws {
        let parser = SourceSyntaxParser()
        func tree(_ literal: String, _ revision: String) throws -> SyntaxNode {
            try parser.parse(SourceSnapshot(
                path: "sample.py",
                revision: RevisionIdentity(revision),
                language: .python,
                text: "def f():\n    return \"a\(literal)\"\n"
            )).root
        }
        let old = try tree("\u{0315}\u{0300}", "old")
        let new = try tree("\u{0300}\u{0315}", "new")
        XCTAssertNotEqual(old.structuralDigest, new.structuralDigest)
        XCTAssertTrue(GumTreeMatcher().match(old: old, new: new).operations.contains { $0.kind == .update })
    }

    func testAmbiguousIdenticalSubtreesMapByParent() throws {
        let old = try body("""
        func route() {
            if alpha {
                audit(value: 1)
                record(first, one)
            }
            if beta {
                audit(value: 1)
                record(second, two)
            }
        }
        """)
        let new = try body("""
        func route() {
            if beta {
                audit(value: 1)
                record(second, two)
                trace(beta)
            }
            if alpha {
                audit(value: 1)
                record(first, one)
                trace(alpha)
            }
        }
        """)
        let script = GumTreeMatcher().match(old: old, new: new)
        let oldAudits = nodes(in: old, kind: "call_expression", text: "audit(value: 1)")
        let newAudits = nodes(in: new, kind: "call_expression", text: "audit(value: 1)")

        XCTAssertEqual(oldAudits.count, 2)
        XCTAssertEqual(newAudits.count, 2)
        // Position alone would pair the first copies; their parents' mapped siblings say the blocks swapped.
        XCTAssertEqual(image(of: oldAudits[0], in: script), newAudits[1].id)
        XCTAssertEqual(image(of: oldAudits[1], in: script), newAudits[0].id)
        XCTAssertEqual(mapping(of: oldAudits[0], in: script)?.confidence.score, 1)
    }

    /// Each wrapper only clears the Dice threshold once its items are mapped and recovered, which
    /// requires visiting children before parents. Sibling wrappers share a kind and differ in shape,
    /// so recovery at the root cannot pair them instead.
    func testBottomUpIsPostOrder() {
        func item(_ tokens: [String]) -> Sketch {
            .node("item", [
                .node("anchor", [.leaf("name", tokens[0])]),
                .node("anchor", [.leaf("name", tokens[1])]),
                .leaf("tok", tokens[2])
            ])
        }
        func wrap(_ prefix: String, changed: Bool) -> Sketch {
            let mark = changed ? "*" : ""
            var children = [
                item(["\(prefix)a", "\(prefix)b", "\(prefix)x\(mark)"]),
                item(["\(prefix)c", "\(prefix)d", "\(prefix)y\(mark)"])
            ]
            children += (1 ... 5).map { Sketch.leaf("tok", "\(prefix)e\($0)\(mark)") }
            if changed {
                children.append(.leaf("tok", "\(prefix)extra"))
            }
            return .node("wrap", children)
        }
        let old = Sketch.node("block", [wrap("p", changed: false), wrap("q", changed: false)]).build(side: "old")
        let new = Sketch.node("block", [wrap("p", changed: true), wrap("q", changed: true)]).build(side: "new")
        let script = GumTreeMatcher().match(old: old, new: new)

        for index in 0 ..< 2 {
            let pair = mapping(of: old.children[index], in: script)
            XCTAssertEqual(pair?.newID, new.children[index].id)
            // 12 of 17 old and 18 new descendants are mapped when the wrapper is visited.
            XCTAssertEqual(try XCTUnwrap(pair?.confidence.score), 24.0 / 35.0, accuracy: 1e-9)
        }
        let updates = script.operations.filter { $0.kind == .update }
        XCTAssertEqual(updates.count, 14)
    }

    func testRecoveryAlignsUnequalSiblingCounts() throws {
        // c7a44c1: the loop body loses `let label` while `let caseNode` changes its last argument.
        let old = try body("""
        func lowerCases(cases: [SyntaxNode], decision: FlowNode) throws {
            var caseNodes: [FlowNode] = []
            for branch in cases {
                let label = branch.flowCaseLabel(rules: profile.noise)
                let caseNode = try sourceNode(branch, kind: .switchCase, label: label)
                caseNodes.append(caseNode)
                try appendEdge(source: decision.id, target: caseNode.id, kind: .switchCase, label: label)
            }
        }
        """)
        let new = try body("""
        func lowerCases(cases: [SyntaxNode], decision: FlowNode) throws {
            var caseNodes: [FlowNode] = []
            for branch in cases {
                let caseNode = try sourceNode(branch, kind: .switchCase, label: compact(branch.flowCaseSourceHeader))
                caseNodes.append(caseNode)
                try appendEdge(
                    source: decision.id,
                    target: caseNode.id,
                    kind: .switchCase,
                    label: branch.flowCaseLabel(rules: profile.noise)
                )
            }
        }
        """)
        let script = GumTreeMatcher().match(old: old, new: new)
        let oldLabel = try XCTUnwrap(nodes(in: old, kind: "property_declaration", prefix: "let label").first)
        let oldCase = try XCTUnwrap(nodes(in: old, kind: "property_declaration", prefix: "let caseNode").first)
        let newCase = try XCTUnwrap(nodes(in: new, kind: "property_declaration", prefix: "let caseNode").first)

        XCTAssertEqual(image(of: oldCase, in: script), newCase.id)
        XCTAssertNil(image(of: oldLabel, in: script))
        XCTAssertTrue(script.operations.contains(EditOperation(kind: .delete, oldID: oldLabel.id, newID: nil)))
        XCTAssertFalse(script.operations.contains { $0.oldID == oldCase.id && $0.kind == .delete })
        XCTAssertFalse(script.operations.contains { $0.newID == newCase.id && $0.kind == .insert })
    }

    /// No shape, isomorphism or unique kind pairs these rows; the order-preserving token alignment does.
    func testRecoveryAlignmentPairsMostSimilarSiblingOfRepeatedKind() {
        func row(_ tokens: String) -> Sketch {
            .node("row", tokens.map { .leaf("tok", String($0)) })
        }
        let old = Sketch.node("block", [row("xyz"), row("pqr"), row("st")]).build(side: "old")
        let new = Sketch.node("block", [row("pqrnm"), row("stuv")]).build(side: "new")
        let script = GumTreeMatcher().match(old: old, new: new)

        XCTAssertNil(image(of: old.children[0], in: script))
        XCTAssertEqual(image(of: old.children[1], in: script), new.children[0].id)
        XCTAssertEqual(image(of: old.children[2], in: script), new.children[1].id)
        XCTAssertEqual(try XCTUnwrap(mapping(of: old.children[1], in: script)).confidence.score, 0.75)
        for (oldLeaf, newLeaf) in zip(old.children[1].children, new.children[0].children) {
            XCTAssertEqual(image(of: oldLeaf, in: script), newLeaf.id)
        }
        XCTAssertEqual(script.operations.filter { $0.kind == .insert }.count, 4)
        XCTAssertEqual(script.operations.filter { $0.kind == .delete }.count, 4)
    }

    func testMovedStatementMapsAsMove() throws {
        let old = try body("""
        func update() {
            prepare(items)
            let total = items.count
            render(total)
            finish(total)
            if ready {
                notify(total)
            }
            audit(total, items)
        }
        """)
        let new = try body("""
        func update() {
            let total = items.count
            render(total)
            prepare(items)
            finish(total)
            if ready {
                notify(total)
                audit(total, items)
            }
        }
        """)
        let script = GumTreeMatcher().match(old: old, new: new)
        let moved = Set(script.operations.filter { $0.kind == .move }.compactMap(\.oldID))
        let reordered = try XCTUnwrap(nodes(in: old, kind: "call_expression", text: "prepare(items)").first)
        let reparented = try XCTUnwrap(nodes(in: old, kind: "call_expression", text: "audit(total, items)").first)
        let stable = old.children.first { $0.kind == "statements" }?.children ?? []

        XCTAssertEqual(
            image(of: reordered, in: script),
            nodes(in: new, kind: "call_expression", text: "prepare(items)").first?.id
        )
        XCTAssertEqual(
            image(of: reparented, in: script),
            nodes(in: new, kind: "call_expression", text: "audit(total, items)").first?.id
        )
        XCTAssertEqual(moved.intersection(stable.map(\.id)), [reordered.id, reparented.id])
        XCTAssertFalse(script.operations.contains { $0.kind == .insert || $0.kind == .delete })
    }

    /// Repeated identical calls tie on parent similarity, so post-order distance and IDs decide: the
    /// second `a` takes the nearest free copy, and `c` and `d` differ only in text, so recovery pairs them
    /// by shape. Building each tree with its siblings constructed in the opposite order changes nothing.
    func testMatchingIsDeterministicAcrossRuns() throws {
        func call(_ name: String) -> Sketch {
            .node("call", [.leaf("name", name), .leaf("punct", "("), .leaf("punct", ")")])
        }
        let oldSketch = Sketch.node("block", [call("a"), call("a"), call("a"), call("b"), call("c")])
        let newSketch = Sketch.node("block", [call("a"), call("b"), call("a"), call("d"), call("a"), call("a")])
        let forward = GumTreeMatcher().match(
            old: oldSketch.build(side: "old"),
            new: newSketch.build(side: "new")
        )
        let reversed = GumTreeMatcher().match(
            old: oldSketch.buildReversed(side: "old"),
            new: newSketch.buildReversed(side: "new")
        )

        XCTAssertEqual(forward, reversed)
        XCTAssertEqual(statementPairs(forward, old: oldSketch, new: newSketch), [
            "0->0", "1->4", "2->2", "3->1", "4->3"
        ])

        let source = try fixture("SwiftLexicalLookup-old")
        let target = try fixture("SwiftLexicalLookup-new")
        let first = try GumTreeMatcher().match(old: parse(source), new: parse(target))
        let second = try GumTreeMatcher().match(old: parse(source), new: parse(target))
        XCTAssertEqual(first, second)
    }

    func testLargeTreeMatchesQuickly() throws {
        let old = try parse(generatedSource(statements: 170, revision: 0))
        let new = try parse(generatedSource(statements: 170, revision: 1))
        let oldCount = old.descendants.count
        let newCount = new.descendants.count
        var script: EditScript?
        let elapsed = ContinuousClock().measure {
            script = GumTreeMatcher().match(old: old, new: new)
        }

        XCTAssertGreaterThan(oldCount, 4500)
        XCTAssertGreaterThan(newCount, 4500)
        XCTAssertLessThan(elapsed, .milliseconds(1000), "matched \(oldCount)×\(newCount) nodes in \(elapsed)")
        XCTAssertGreaterThan(try XCTUnwrap(script).mappings.count, oldCount * 9 / 10)
    }

    // MARK: - Helpers

    private func body(_ source: String) throws -> SyntaxNode {
        let tree = try parser.parse(snapshot(source))
        return try XCTUnwrap(extractor.entities(in: tree).first).body
    }

    private func parse(_ source: String) throws -> SyntaxNode {
        try parser.parse(snapshot(source)).root
    }

    private func nodes(in root: SyntaxNode, kind: String, text: String) -> [SyntaxNode] {
        root.descendants.filter { $0.kind == kind && $0.text == text }
    }

    private func nodes(in root: SyntaxNode, kind: String, prefix: String) -> [SyntaxNode] {
        root.descendants.filter { $0.kind == kind && $0.text.hasPrefix(prefix) }
    }

    private func mapping(of node: SyntaxNode, in script: EditScript) -> SyntaxMapping? {
        script.mappings.first { $0.oldID == node.id }
    }

    private func image(of node: SyntaxNode, in script: EditScript) -> StableID? {
        mapping(of: node, in: script)?.newID
    }

    private func statementPairs(_ script: EditScript, old: Sketch, new: Sketch) -> [String] {
        let oldRoot = old.build(side: "old")
        let newRoot = new.build(side: "new")
        return oldRoot.children.enumerated().compactMap { oldIndex, child in
            guard let target = image(of: child, in: script),
                  let newIndex = newRoot.children.firstIndex(where: { $0.id == target })
            else { return nil }
            return "\(oldIndex)->\(newIndex)"
        }
    }

    /// A Swift file whose single function has `statements` lines; `revision` 1 edits, inserts,
    /// deletes and moves a deterministic subset of them.
    private func generatedSource(statements: Int, revision: Int) -> String {
        var lines: [String] = []
        for index in 0 ..< statements {
            let line = "    let value\(index) = compute(\(index), items[\(index % 7)]) + offset * \(index % 5)"
            switch (revision, index % 13) {
            case (1, 3):
                lines.append(line.replacingOccurrences(of: "offset", with: "scale"))
            case (1, 5):
                continue
            case (1, 8):
                lines.append(line)
                lines.append("    audit(value\(index), label: \"inserted \(index)\")")
            default:
                lines.append(line)
            }
        }
        if revision == 1 {
            lines.swapAt(10, 40)
        }
        return "func generated(items: [Int], offset: Int, scale: Int) {\n" + lines.joined(separator: "\n") + "\n}\n"
    }
}

/// A compact synthetic syntax tree. Node IDs derive from the side and the child path, so the same
/// sketch always builds the same tree regardless of construction order.
private indirect enum Sketch {
    case leaf(String, String)
    case node(String, [Sketch])

    func build(side: String, path: [Int] = []) -> SyntaxNode {
        switch self {
        case let .leaf(kind, text):
            make(side: side, path: path, kind: kind, text: text, children: [])
        case let .node(kind, children):
            make(side: side, path: path, kind: kind, children: children.enumerated().map {
                $1.build(side: side, path: path + [$0])
            })
        }
    }

    /// Builds the same tree as `build`, constructing siblings last to first.
    func buildReversed(side: String, path: [Int] = []) -> SyntaxNode {
        switch self {
        case let .leaf(kind, text):
            return make(side: side, path: path, kind: kind, text: text, children: [])
        case let .node(kind, children):
            var built: [SyntaxNode] = []
            for index in children.indices.reversed() {
                built.append(children[index].buildReversed(side: side, path: path + [index]))
            }
            return make(side: side, path: path, kind: kind, children: built.reversed())
        }
    }

    private func make(
        side: String, path: [Int], kind: String, text: String? = nil, children: [SyntaxNode]
    ) -> SyntaxNode {
        let location = SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
        return SyntaxNode(
            id: StableID(namespace: "sketch", components: [side] + path.map(String.init)),
            kind: kind,
            range: SourceRange(start: location, end: location),
            text: text ?? children.map(\.text).joined(separator: " "),
            children: children
        )
    }
}
