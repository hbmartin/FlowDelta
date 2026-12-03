@testable import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaParse
import Foundation
import XCTest

/// The rewrite rules stay near-linear on a large function: each reads a node's neighbors and data edges through
/// indexes built once, and walks each statement's syntax with one path stack.
///
/// Building the flow of a function this long takes far longer than classifying it, so the test builds the
/// straight-line graphs, data edges and pairs itself, from the parsed bodies, and times only the classifier.
final class RewritePerformanceTests: XCTestCase {
    /// 1,250 blocks, each an inlined local (two rewritten statements) and a Swift `&=` that replaces its expansion
    /// (two more), between calls that keep their place.
    func testFiveThousandRewrittenNodesClassifyQuickly() throws {
        let blocks = 1250
        let old = try Self.side(Self.function(blocks: blocks, isNew: false), name: "old")
        let new = try Self.side(Self.function(blocks: blocks, isNew: true), name: "new")
        var drafts = Self.drafts(old: old.statements, new: new.statements, blocks: blocks)
        let change = EntityChange(kind: .modified, old: old.entity, new: new.entity, confidence: nil)

        let start = Date()
        let classifier = FlowRewriteClassifier(
            entityChange: change,
            editScript: nil,
            oldGraph: old.graph,
            newGraph: new.graph,
            oldDataGraph: old.data,
            newDataGraph: new.data,
            noise: FlowNoiseClassifier(entityChange: change)
        )
        classifier.classify(&drafts)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(elapsed, 5, "classifying \(drafts.count) drafts took \(elapsed) s")
        XCTAssertEqual(drafts.filter { $0.noise == .rewrite }.count, 4 * blocks)
        XCTAssertEqual(drafts.filter { $0.state != .retained && $0.noise == nil }.map(\.id), [])
    }

    // MARK: Support

    /// One side: its entity, its statements as flow nodes in order, a straight-line graph through them, and the data
    /// edge from each local `t…` to the statement after it.
    private struct Side {
        let entity: SourceEntity
        let statements: [FlowNode]
        let graph: ControlFlowGraph
        let data: DataFlowGraph
    }

    /// A Swift function of `blocks` blocks.
    private static func function(blocks: Int, isNew: Bool) -> String {
        var body = ""
        for index in 0 ..< blocks {
            let shared = "(b\(index) + c\(index)) * e\(index)"
            body += isNew
                ? "    x\(index) = a * \(index) - \(shared)\n    mark(\(index))\n    y &= \(index)\n"
                : "    let t\(index) = a * \(index)\n    x\(index) = t\(index) - \(shared)\n    mark(\(index))\n"
                + "    y = y & \(index)\n"
            body += "    note(\(index))\n"
        }
        return "func run(a: Int) -> Int {\n    var y = a\n" + body + "    return y\n}\n"
    }

    private static func side(_ text: String, name: String) throws -> Side {
        let snapshot = SourceSnapshot(path: "run.swift", revision: RevisionIdentity(name), language: .swift, text: text)
        let entity = try XCTUnwrap(SourceEntityExtractor().entities(in: SourceSyntaxParser().parse(snapshot)).first)
        let list = try XCTUnwrap(entity.body.firstDescendant(kind: "statements"))
        let statements = list.children.enumerated().map { order, syntax in
            FlowNode(
                id: StableID(rawValue: "\(name):\(order)"),
                kind: .basicBlock,
                label: syntax.text,
                syntaxIDs: [syntax.id],
                sourceOrder: order + 1
            )
        }
        func node(_ kind: FlowNodeKind, order: Int) -> FlowNode {
            FlowNode(id: StableID(rawValue: "\(name):\(kind)"), kind: kind, label: "\(kind)", sourceOrder: order)
        }
        let entry = node(.entry, order: 0)
        let exit = node(.exit, order: statements.count + 1)
        let errorExit = node(.errorExit, order: statements.count + 2)
        let chain = [entry] + statements + [exit]
        let graph = ControlFlowGraph(
            entityID: entity.id,
            nodes: chain + [errorExit],
            edges: zip(chain, chain.dropFirst()).map { FlowEdge(source: $0.id, target: $1.id, kind: .fallthrough) },
            entryID: entry.id,
            exitID: exit.id,
            errorExitID: errorExit.id
        )
        let data = zip(statements, statements.dropFirst()).compactMap { declaration, use -> DataFlowEdge? in
            let words = declaration.label.split(separator: " ")
            guard words.count > 1, words[0] == "let" else { return nil }
            return DataFlowEdge(symbol: String(words[1]), definition: declaration.id, use: use.id)
        }
        return Side(
            entity: entity,
            statements: statements,
            graph: graph,
            data: DataFlowGraph(entityID: entity.id, edges: data)
        )
    }

    /// The drafts the pairing would make: each block's `let` removed and its use modified, the Swift `&=` added and
    /// its expansion removed, and every other statement retained.
    private static func drafts(old: [FlowNode], new: [FlowNode], blocks: Int) -> [NodeDraft] {
        var result: [NodeDraft] = []
        func draft(_ old: FlowNode?, _ new: FlowNode?, _ state: DeltaState) {
            let id = StableID(rawValue: "draft:\(old?.id.rawValue ?? "-"):\(new?.id.rawValue ?? "-")")
            result.append(NodeDraft(id: id, old: old, new: new, state: state, confidence: nil, noise: nil))
        }
        draft(old[0], new[0], .retained)
        for block in 0 ..< blocks {
            let before = 1 + 5 * block
            let after = 1 + 4 * block
            draft(old[before], nil, .removed)
            draft(old[before + 1], new[after], .modified)
            draft(old[before + 2], new[after + 1], .retained)
            draft(old[before + 3], nil, .removed)
            draft(nil, new[after + 2], .added)
            draft(old[before + 4], new[after + 3], .retained)
        }
        draft(old[old.count - 1], new[new.count - 1], .retained)
        return result
    }
}
