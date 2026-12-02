import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaFlow
import XCTest

final class BuilderSynthesisTests: XCTestCase {
    func testSwiftSynthesizedNodesNameTheirRoleAndOwner() throws {
        let built = try BuiltGraph(path: "run.swift", language: .swift, text: """
        func run(items: [Int]) throws -> Int {
            var total = 0
            defer { log(total) }
            for item in items { total += item }
            while total > 10 { total -= 1 }
            repeat { total += 2 } while total < 5
            switch total {
            case 0: return 0
            default: break
            }
            do {
                try check(total)
            } catch {
                return -1
            }
            return total
        }
        """)

        XCTAssertEqual(built.synthesis(of: "after for"), [.init(FlowNodeSynthesis.loopExit, "for_statement")])
        XCTAssertEqual(built.synthesis(of: "after while"), [.init(FlowNodeSynthesis.loopExit, "while_statement")])
        XCTAssertEqual(
            built.synthesis(of: "after repeat"),
            [.init(FlowNodeSynthesis.loopExit, "repeat_while_statement")]
        )
        XCTAssertEqual(built.synthesis(of: "repeat"), [.init(FlowNodeSynthesis.loopBody, "repeat_while_statement")])
        XCTAssertEqual(built.synthesis(of: "after switch"), [.init(FlowNodeSynthesis.switchJoin, "switch_statement")])
        XCTAssertEqual(built.synthesis(of: "after do"), [.init(FlowNodeSynthesis.doJoin, "do_statement")])
        XCTAssertEqual(built.synthesis(of: "catch"), [.init(FlowNodeSynthesis.catchDispatch, "do_statement")])
        let copies = built.synthesis(of: "defer defer { log(total) }")
        XCTAssertGreaterThan(copies.count, 1, "Each way out of the function runs its own copy")
        XCTAssertEqual(Set(copies), [.init(FlowNodeSynthesis.deferCopy, "defer_statement")])
        XCTAssertNil(built.node("register defer { log(total) }").synthesis)
        built.assertSynthesisContract()
    }

    func testGenericSynthesizedNodesNameTheirRoleAndOwner() throws {
        let built = try BuiltGraph(path: "run.js", language: .javascript, text: """
        function run(items) {
          let total = 0;
          for (const item of items) { total += item; }
          switch (total) { case 0: return 0; default: break; }
          try { check(total); } catch (error) { report(error); } finally { done(); }
          try { return total; } finally { done(); }
        }
        """)

        XCTAssertEqual(built.synthesis(of: "after loop"), [.init(FlowNodeSynthesis.loopExit, "for_in_statement")])
        XCTAssertEqual(built.synthesis(of: "after switch"), [.init(FlowNodeSynthesis.switchJoin, "switch_statement")])
        XCTAssertEqual(
            built.synthesis(of: "try"),
            Array(repeating: .init(FlowNodeSynthesis.tryEntry, "try_statement"), count: 2)
        )
        XCTAssertEqual(
            built.synthesis(of: "after try"),
            Array(repeating: .init(FlowNodeSynthesis.tryJoin, "try_statement"), count: 2)
        )
        XCTAssertEqual(built.synthesis(of: "catch"), [.init(FlowNodeSynthesis.catchDispatch, "try_statement")])
        XCTAssertEqual(
            built.synthesis(of: "finally"),
            [.init(FlowNodeSynthesis.finallyEntry, "finally_clause")],
            "Only the first finally is reached normally; the second runs only as a copy"
        )
        XCTAssertEqual(
            Set(built.synthesis(of: "finally finally { done(); }")),
            [.init(FlowNodeSynthesis.deferCopy, "finally_clause")],
            "A return through finally runs a copy of the clause"
        )
        built.assertSynthesisContract()
    }

    func testPythonExceptionGroupGatesNameTheirClause() throws {
        let built = try BuiltGraph(path: "run.py", language: .python, text: """
        def run():
            try:
                work()
            except* ValueError as errors:
                handle(errors)
            except* TypeError:
                pass
        """)

        XCTAssertEqual(
            built.synthesis(of: "remaining exceptions"),
            Array(repeating: .init(FlowNodeSynthesis.exceptionGroupGate, "except_group_clause"), count: 2)
        )
        let gates = built.graph.nodes.filter { $0.synthesis?.role == FlowNodeSynthesis.exceptionGroupGate }
        XCTAssertEqual(Set(gates.compactMap(\.synthesis?.ownerSyntaxID)).count, 2, "Each clause owns its own gate")
        built.assertSynthesisContract()
    }

    func testGenericLoopExitIDsIncludeTheEntity() throws {
        for (path, language) in [("loop.js", SourceLanguage.javascript), ("loop.swift", .swift)] {
            let text = language == .swift
                ? "func walk(items: [Int]) { for item in items { use(item) } }"
                : "function walk(items) { for (const item of items) { use(item); } }"
            let analysis = try SourceAnalyzer().analyze(SourceSnapshot(
                path: path,
                revision: RevisionIdentity("r"),
                language: language,
                text: text
            ))
            let entity = try XCTUnwrap(analysis.entities.first)
            let twin = SourceEntity(
                id: StableID(namespace: "entity", components: ["twin"]),
                kind: entity.kind,
                name: entity.name,
                qualifiedName: entity.qualifiedName,
                path: entity.path,
                range: entity.range,
                body: entity.body
            )
            let builder = SourceControlFlowBuilder()
            let first = try builder.build(for: entity, language: language)
            let second = try builder.build(for: twin, language: language)
            let exits = [first, second].map { graph in
                graph.nodes.first { $0.synthesis?.role == FlowNodeSynthesis.loopExit }?.id
            }
            XCTAssertNotNil(exits[0], path)
            XCTAssertNotEqual(exits[0], exits[1], path)
        }
    }

    func testCommentsOfEveryKindAreNotStatements() throws {
        for (path, language, text) in [
            ("run.swift", SourceLanguage.swift, "func run() {\n  work()\n  // line\n  /* block */\n  done()\n}"),
            ("run.js", .javascript, "function run() {\n  work();\n  // line\n  /* block */\n  done();\n}"),
            ("run.go", .go, "package p\nfunc run() {\n\twork()\n\t// line\n\t/* block */\n\tdone()\n}")
        ] {
            let built = try BuiltGraph(path: path, language: language, text: text)
            let statements = built.graph.nodes.filter { !$0.isStructural }.map(\.label)
            XCTAssertEqual(statements.count, 2, "\(path): \(statements)")
            XCTAssertTrue(statements.allSatisfy { $0.hasPrefix("work()") || $0.hasPrefix("done()") }, path)
        }
    }

    func testDeferCopiesDifferByTheirIncomingEdge() throws {
        let built = try BuiltGraph(path: "run.swift", language: .swift, text: """
        func run() throws {
            defer { log() }
            try work()
        }
        """)
        built.assertSynthesisContract()
        let copies = built.graph.nodes.filter { $0.synthesis?.role == FlowNodeSynthesis.deferCopy }
        let incoming = copies.compactMap { copy in
            built.graph.edges.first { $0.target == copy.id && $0.kind == .deferredFlow }
        }
        XCTAssertEqual(incoming.count, copies.count)
        XCTAssertGreaterThan(incoming.count, Set(incoming.map(\.source)).count, "Two copies follow `try work()`")
        XCTAssertEqual(Set(incoming.map { "\($0.source.rawValue) \($0.label ?? "")" }).count, incoming.count)
    }

    func testRoleVocabularyIsDistinct() {
        XCTAssertEqual(Set(FlowNodeSynthesis.roles).count, FlowNodeSynthesis.roles.count)
        XCTAssertEqual(
            FlowNodeSynthesis.roles.filter { FlowNodeSynthesis(role: $0, ownerSyntaxID: node("x")).executesOwner },
            [FlowNodeSynthesis.deferCopy]
        )
    }

    private func node(_ name: String) -> StableID {
        StableID(rawValue: name)
    }
}

/// A role and the syntax kind of its owner.
struct SynthesisSummary: Hashable, CustomStringConvertible {
    let role: String
    let ownerKind: String

    init(_ role: String, _ ownerKind: String) {
        self.role = role
        self.ownerKind = ownerKind
    }

    var description: String {
        "\(role)@\(ownerKind)"
    }
}

/// The flow graph of a file's first callable, with its syntax for lookups.
struct BuiltGraph {
    let graph: ControlFlowGraph
    let dataGraph: DataFlowGraph?
    let syntaxByID: [StableID: SyntaxNode]
    let text: String

    init(path: String, language: SourceLanguage, text: String) throws {
        let analysis = try SourceAnalyzer().analyze(SourceSnapshot(
            path: path,
            revision: RevisionIdentity("r"),
            language: language,
            text: text
        ))
        let entity = try XCTUnwrap(analysis.entities.first { analysis.graphs[$0.id] != nil })
        graph = try XCTUnwrap(analysis.graphs[entity.id])
        dataGraph = analysis.dataGraphs[entity.id]
        syntaxByID = Dictionary(
            ([analysis.tree.root] + analysis.tree.root.descendants).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        self.text = text
    }

    func node(_ label: String, file: StaticString = #filePath, line: UInt = #line) -> FlowNode {
        let matches = graph.nodes.filter { $0.label == label }
        XCTAssertEqual(matches.count, 1, "\(label): \(graph.nodes.map(\.label))", file: file, line: line)
        return matches.first ?? graph.nodes[0]
    }

    func synthesis(of label: String) -> [SynthesisSummary] {
        graph.nodes.filter { $0.label == label }.compactMap { node in
            node.synthesis.map { SynthesisSummary($0.role, syntaxByID[$0.ownerSyntaxID]?.kind ?? "?") }
        }
    }

    /// The source text of each of a node's ranges.
    func rangeText(of node: FlowNode) -> [String] {
        node.sourceRanges.map { text.utf16Substring($0.utf16Range) }
    }

    /// Synthesized nodes use known roles and real owners and list no syntax unless they run their owner.
    func assertSynthesisContract(file: StaticString = #filePath, line: UInt = #line) {
        for node in graph.nodes {
            guard let synthesis = node.synthesis else { continue }
            XCTAssertTrue(FlowNodeSynthesis.roles.contains(synthesis.role), node.label, file: file, line: line)
            XCTAssertNotNil(syntaxByID[synthesis.ownerSyntaxID], node.label, file: file, line: line)
            XCTAssertEqual(
                node.syntaxIDs,
                synthesis.executesOwner ? [synthesis.ownerSyntaxID] : [],
                node.label,
                file: file,
                line: line
            )
            XCTAssertFalse(node.isSynthetic, node.label, file: file, line: line)
        }
        for id in [graph.entryID, graph.exitID, graph.errorExitID] {
            XCTAssertNil(graph.node(id: id)?.synthesis, file: file, line: line)
        }
        // Role and owner name one node; copies of deferred code also need their incoming edge's source and label.
        var keys: Set<String> = []
        for node in graph.nodes {
            guard let synthesis = node.synthesis else { continue }
            var key = "\(synthesis.role) \(synthesis.ownerSyntaxID.rawValue)"
            if synthesis.executesOwner {
                let edge = graph.edges.first { $0.target == node.id && $0.kind == .deferredFlow }
                key += " \(edge?.source.rawValue ?? "?") \(edge?.label ?? "?")"
            }
            XCTAssertTrue(keys.insert(key).inserted, "\(node.label) shares \(key)", file: file, line: line)
        }
    }
}
