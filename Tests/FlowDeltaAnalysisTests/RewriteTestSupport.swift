import FlowDeltaCore
import Foundation

/// One small function per language, with a statement, condition or body put in.
enum RewriteSample: CustomStringConvertible {
    case swift, javascript, typescript, go, python, rust

    var description: String {
        path
    }

    var path: String {
        switch self {
        case .swift: "run.swift"
        case .javascript: "run.js"
        case .typescript: "run.ts"
        case .go: "run.go"
        case .python: "run.py"
        case .rust: "src/run.rs"
        }
    }

    var language: SourceLanguage {
        switch self {
        case .swift: .swift
        case .javascript: .javascript
        case .typescript: .typescript
        case .go: .go
        case .python: .python
        case .rust: .rust
        }
    }

    /// A function that sets `x` from `a`, runs `statement`, and returns `x`.
    func function(_ statement: String) -> String {
        switch self {
        case .swift:
            "func run(a: Int, b: Int, o: Box) -> Int {\n    var x = a\n    \(statement)\n    return x\n}\n"
        case .javascript:
            "function run(a, b, o) {\n  let x = a;\n  \(statement);\n  return x;\n}\n"
        case .typescript:
            "function run(a: number, b: number, o: Box): number {\n  let x = a;\n  \(statement);\n  return x;\n}\n"
        case .go:
            "package run\n\nfunc run(a, b int, s *S) int {\n\tx := a\n\t\(statement)\n\treturn x\n}\n"
        case .python:
            "def run(a, b):\n    x = a\n    \(statement)\n    return x\n"
        case .rust:
            "fn run(a: i64, b: i64, s: &mut S) -> i64 {\n    let mut x = a;\n    \(statement);\n    x\n}\n"
        }
    }

    /// A function that returns 1 when `condition` holds and 0 otherwise.
    func condition(_ condition: String) -> String {
        switch self {
        case .swift:
            "func run(a: Int, b: Int, limit: Int, ok: Bool) -> Int {\n    if \(condition) {\n        return 1\n    }\n"
                + "    return 0\n}\n"
        case .javascript:
            "function run(a, b, limit, ok) {\n  if (\(condition)) {\n    return 1;\n  }\n  return 0;\n}\n"
        case .typescript:
            "function run(a: number, b: number, limit: number, ok: boolean): number {\n  if (\(condition)) {\n"
                + "    return 1;\n  }\n  return 0;\n}\n"
        case .go:
            "package run\n\nfunc run(a, b, limit int, ok bool) int {\n\tif \(condition) {\n\t\treturn 1\n\t}\n"
                + "\treturn 0\n}\n"
        case .python:
            "def run(a, b, limit, ok):\n    if \(condition):\n        return 1\n    return 0\n"
        case .rust:
            "fn run(a: i64, b: i64, limit: i64, ok: bool) -> i64 {\n    if \(condition) {\n        return 1;\n    }\n"
                + "    0\n}\n"
        }
    }

    /// A function with `body` as its statements.
    func body(_ body: String) -> String {
        switch self {
        case .swift:
            "func run(a: Int, b: Int, c: Int, ok: Bool, items: [Int]) -> Int {\n    \(body)\n}\n"
        case .javascript:
            "function run(a, b, c, ok) {\n  \(body)\n}\n"
        case .typescript:
            "export function run(a: Item, c: number, r: number): number {\n  \(body)\n}\n"
        case .go:
            "package run\n\nfunc run(price, rate, a, b float64) float64 {\n\t\(body)\n}\n"
        case .python:
            "def run(a, b):\n    \(body)\n"
        case .rust:
            "fn run(price: f64, rate: f64, a: f64, b: f64) -> f64 {\n    \(body)\n}\n"
        }
    }

    func comparison(old: String, new: String) -> RevisionComparison {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return RevisionComparison(base: base, target: target, files: [FileComparison(
            old: SourceSnapshot(path: path, revision: base, language: language, text: old),
            new: SourceSnapshot(path: path, revision: target, language: language, text: new)
        )])
    }
}

/// A hand-built function delta in which `t` is inlined into `u`: old `entry → p → t → u → exit`, new
/// `entry → p → u → exit`.
struct RewriteGraphFixture {
    private func node(_ name: String, _ kind: FlowNodeKind = .basicBlock, order: Int) -> FlowNode {
        FlowNode(id: StableID(rawValue: name), kind: kind, label: name, sourceOrder: order)
    }

    func inline(
        declarationNoise: FlowNoiseLevel? = .rewrite,
        newEdgeKind: FlowEdgeKind = .fallthrough,
        extraNewEdge: Bool = false
    ) -> FunctionFlowDelta {
        let entry = node("entry", .entry, order: 0)
        let exit = node("exit", .exit, order: 9)
        let errorExit = node("error", .errorExit, order: 10)
        let first = node("p", order: 1)
        let local = node("t", order: 2)
        let use = node("u", order: 3)
        let shared = [
            FlowEdge(source: entry.id, target: first.id, kind: .fallthrough),
            FlowEdge(source: use.id, target: exit.id, kind: .fallthrough)
        ]
        let oldOnly = [
            FlowEdge(source: first.id, target: local.id, kind: .fallthrough),
            FlowEdge(source: local.id, target: use.id, kind: .fallthrough)
        ]
        var newOnly = [FlowEdge(source: first.id, target: use.id, kind: newEdgeKind)]
        if extraNewEdge {
            newOnly.append(FlowEdge(source: first.id, target: exit.id, kind: .returnFlow))
        }
        let oldGraph = graph([entry, first, local, use, exit, errorExit], shared + oldOnly)
        let newGraph = graph([entry, first, use, exit, errorExit], shared + newOnly)
        var nodes = [entry, first, exit, errorExit].map { node in
            FlowNodeDelta(id: node.id, old: node, new: node, state: .retained)
        }
        nodes.append(FlowNodeDelta(id: use.id, old: use, new: use, state: .modified, noise: .rewrite))
        nodes.append(FlowNodeDelta(id: local.id, old: local, new: nil, state: .removed, noise: declarationNoise))
        let edges = shared.map { FlowEdgeDelta(id: $0.id, old: $0, new: $0, state: .retained) }
            + oldOnly.map { FlowEdgeDelta(id: $0.id, old: $0, new: nil, state: .removed) }
            + newOnly.map { FlowEdgeDelta(id: $0.id, old: nil, new: $0, state: .added) }
        return FunctionFlowDelta(
            id: StableID(rawValue: "function"),
            entityChange: EntityChange(kind: .modified, old: nil, new: nil, confidence: nil),
            editScript: nil,
            oldGraph: oldGraph,
            newGraph: newGraph,
            nodes: nodes,
            edges: edges
        )
    }

    private func graph(_ nodes: [FlowNode], _ edges: [FlowEdge]) -> ControlFlowGraph {
        ControlFlowGraph(
            entityID: StableID(rawValue: "entity"),
            nodes: nodes,
            edges: edges,
            entryID: StableID(rawValue: "entry"),
            exitID: StableID(rawValue: "exit"),
            errorExitID: StableID(rawValue: "error")
        )
    }
}
