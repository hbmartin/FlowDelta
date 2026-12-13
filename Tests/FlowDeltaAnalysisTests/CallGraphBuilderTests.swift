@testable import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Pins the tree-sitter shapes that `CallGraphBuilder` reads call sites from, in each language: which expressions
/// are calls, what each call names, and how.
final class CallGraphBuilderTests: XCTestCase {
    func testSwiftCallShapes() throws {
        let sites = try callSites(of: .swift, at: "F.swift", """
        func f() {
            foo(1)
            x.bar(label: 2)
            self.baz()
            let made = .make(1)
            groups[key]
            handlers[k]()
            g(x)(y)
            a.b(c)(d)
            (h)()
            x?.opt()
            y!.bang()
            run(1, 2) { }
            build(a: 1) { } other: { }
            list.map { $0.go() }
            try outer.inner.leaf()
            _ = pair.0()
            super.sup()
        }
        """)

        XCTAssertEqual(sites, [
            "foo(_:)", "x.bar(label:)", "•.baz()", ".make(_:)", "g(_:)", "a.b(_:)", "x.opt()", "•.bang()",
            "run(_:_:{})", "build(a:{}other:{})", "list.map({})", "$0.go()", "•.leaf()", "•.sup()"
        ])
    }

    func testSwiftSubscriptsAreNeverCalls() throws {
        let sites = try callSites(of: .swift, at: "F.swift", """
        func f() {
            var groups: [String: [Int]] = [:]
            groups[key, default: []].append(1)
            model.groups[id] = nil
            let first = groups[key]
            matrix[0][1]
        }
        """)

        XCTAssertEqual(sites, ["•.append(_:)"])
    }

    func testTypeScriptCallShapes() throws {
        let sites = try callSites(of: .typescript, at: "c.ts", function: "constructor", """
        class C extends B {
          constructor() {
            super();
            foo(1); x.bar(2); this.baz(); a[k](); g(x)(y); a.b(c)(d); new Foo(); super.s(); (h)(); x?.opt();
            (() => 1)(); x["k"](); obj.#priv(); generic<T>(); list.map(item => item.go());
          }
        }
        """)

        XCTAssertEqual(
            sites,
            ["foo", "x.bar", "•.baz", "g", "a.b", "Foo", "•.s", "x.opt", "obj.#priv", "generic", "list.map"]
        )
    }

    func testJavaScriptCallShapes() throws {
        let sites = try callSites(of: .javascript, at: "f.js", """
        function f() {
          foo(1); x.bar(2); handlers[k](); g(x)(y); new ns.Widget(); (function () {})();
        }
        """)

        XCTAssertEqual(sites, ["foo", "x.bar", "g", "ns.Widget"])
    }

    func testPythonCallShapes() throws {
        let sites = try callSites(of: .python, at: "f.py", """
        def f():
            foo(1); x.bar(2); self.baz(); a[k](); g(x)(y); a.b(c)(d); (h)(); super().s(); mod.fn()
            (lambda: 1)()
            handlers["k"](1)
        """)

        XCTAssertEqual(sites, ["foo", "x.bar", "self.baz", "g", "a.b", "•.s", "super", "mod.fn"])
    }

    func testGoCallShapes() throws {
        let sites = try callSites(of: .go, at: "p/f.go", """
        package p
        func f() {
            foo(1); x.Bar(2); handlers[k](); handlers["k"](); g(x)(y); a.b(c)(d); pkg.F(); (h)(); func() {}()
            Pick[int](); pkg.Generic[string](); x.(T).M()
        }
        """)

        XCTAssertEqual(sites, ["foo", "x.Bar", "g", "a.b", "pkg.F", "Pick", "pkg.Generic", "•.M"])
    }

    func testGoIndexedCalleesInstantiateOnlyWhenTheIndexNamesAType() throws {
        let sites = try callSites(of: .go, at: "p/f.go", """
        package p
        func f() {
            Make[T](); Make[time.Duration](); Make[string](); Make[*int](); Make[(int)]()
            funcs[i](); funcs[0](); funcs[key()]()
        }
        """)

        XCTAssertEqual(sites, ["Make", "Make", "Make", "Make", "Make", "key"])
    }

    func testRustCallShapes() throws {
        let sites = try callSites(of: .rust, at: "src/f.rs", """
        fn f() {
            foo(1); x.bar(2); Cart::new(); Self::make(); crate::util::helper(); parse::<u8>(s);
            v.iter().map(|n| n + 1).collect::<Vec<_>>(); (self.handler)(); println!("{}", total(x));
            vec![build(1), other.make()]; std::mem::take(&mut x);
            fn nested() { hidden(); }
        }
        """)

        XCTAssertEqual(sites, [
            "foo", "x.bar", "Cart.new", "Self.make", "crate::util.helper", "parse", "•.collect", "•.map", "v.iter",
            "total", "build", "other.make", "std::mem.take"
        ])
    }

    func testCallsInsideNestedCallablesBelongToThem() throws {
        let sites = try callSites(of: .swift, at: "F.swift", function: "outer", """
        func outer() {
            func inner() { audit() }
            inner()
            let work = { inside() }
        }
        """)

        XCTAssertEqual(sites, ["inner()", "inside()"])
    }

    func testSwiftLabelsMatchAParameterClause() {
        let labels = CallLabels(arguments: ["_", "at"], trailingClosures: [nil, "then"])
        func parameters(_ labels: String...) -> [CallParameter] {
            labels.map { CallParameter(label: $0) }
        }

        XCTAssertTrue(labels.accepts(parameters("_", "at", "body", "then")))
        XCTAssertFalse(labels.accepts(parameters("_", "at", "body", "else")))
        XCTAssertFalse(labels.accepts(parameters("_", "at", "body")))
        XCTAssertEqual(
            CallGraphBuilder.parameterLabels(ofQualifiedName: "Frame.outer(_ value: Int,with handler: () -> Void)"),
            ["_", "with"]
        )
        XCTAssertEqual(CallGraphBuilder.parameterLabels(ofQualifiedName: "free(<T>,_ a: T)"), ["_"])
        XCTAssertEqual(
            CallGraphBuilder.parameterLabels(ofQualifiedName: "Box.map(_ transform: (Int, Int) -> [String: Int])"),
            ["_"]
        )
        XCTAssertEqual(CallGraphBuilder.parameterLabels(ofQualifiedName: "Frame.init()"), [])
        XCTAssertEqual(CallGraphBuilder.parameterLabels(ofQualifiedName: "Frame.width"), nil)
    }

    func testBuildFromChangesResolvesWithoutSnapshots() throws {
        let report = try analyzeMembers([(
            path: "Gauge.swift",
            language: .swift,
            old: "struct Gauge {\n    func run() {}\n    func draw() {}\n}\n",
            new: "struct Gauge {\n    func run() { self.draw() }\n    func draw() {}\n}\n"
        )])
        let graph = CallGraphBuilder().build(from: report.entityChanges)

        XCTAssertEqual(callEdges(in: graph), ["Gauge.run -> Gauge.draw receiver added"])
    }

    // MARK: Support

    /// The call sites in the body of the first callable named `function`, described as `CallSiteDescription` does.
    private func callSites(
        of language: SourceLanguage,
        at path: String,
        function: String = "f",
        _ source: String
    ) throws -> [String] {
        let snapshot = SourceSnapshot(path: path, revision: RevisionIdentity("r"), language: language, text: source)
        let analysis = try SourceAnalyzer().parse(snapshot, limits: .default)
        let entity = try XCTUnwrap(analysis.entities.first { $0.name == function }, function)
        return CallGraphBuilder.callSites(in: entity.body, language: language).map(Self.describe)
    }

    /// `name` for a bare call, `x.name` or `•.name` (an operand that is not an identifier) for a member call and
    /// `.name` for a Swift implicit member, then in Swift the argument labels and trailing closures.
    private static func describe(_ site: CallSite) -> String {
        let head = switch site.shape {
        case .bare: site.name
        case let .member(_, operand): "\(operand ?? "•").\(site.name)"
        case .implicitMember: ".\(site.name)"
        }
        guard let labels = site.labels else { return head }
        let arguments = labels.arguments.map { "\($0):" }.joined()
        let closures = labels.trailingClosures.map { ($0.map { "\($0):" } ?? "") + "{}" }.joined()
        return "\(head)(\(arguments)\(closures))"
    }
}

extension XCTestCase {
    /// Each edge of the graph as `caller -> callee resolution state`, sorted, where a node reads as its qualified
    /// name without parameters and an external callee as `?name`.
    func callEdges(in graph: CallGraph?) -> [String] {
        guard let graph else { return [] }
        let nodes = Dictionary(graph.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func name(_ id: StableID) -> String {
            guard let node = nodes[id] else { return "<missing>" }
            let short = node.name.prefix { $0 != "(" }
            return node.external ? "?\(short)" : String(short)
        }
        return graph.edges.map { edge in
            "\(name(edge.caller)) -> \(name(edge.callee)) \(edge.resolution?.rawValue ?? "-") \(edge.state.rawValue)"
        }.sorted()
    }

    /// The edges from the callers whose short names are listed, as `callEdges(in:)` describes them.
    func callEdges(in report: RevisionFlowDeltaReport, from callers: Set<String>) -> [String] {
        callEdges(in: report.callGraph).filter { edge in
            callers.contains(String(edge.prefix { $0 != " " }))
        }
    }
}
