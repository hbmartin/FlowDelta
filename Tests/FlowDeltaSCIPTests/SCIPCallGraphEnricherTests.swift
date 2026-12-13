import FlowDeltaAnalysis
import FlowDeltaCore
@testable import FlowDeltaSCIP
import XCTest

/// Enrichment from real and synthetic SCIP indexes of Rust and Go, against graphs the analyzer builds.
final class SCIPCallGraphEnricherTests: XCTestCase {
    private let cartRoot = "crates/cart"

    /// rust-analyzer's index of the fixture crate confirms the source-derived edges as `.index` calls, adds the
    /// standard library calls it resolves, and skips operators it attributes to trait methods.
    func testARustAnalyzerIndexConfirmsAndAddsCalls() throws {
        let sources = try cartSources()
        let report = try analyze(sources.map { ($0.key, .rust, $0.value) })
        let enricher = try SCIPCallGraphEnricher(
            indexes: [.init(data: fixture("rust-cart/index.scip"), root: cartRoot)],
            sources: sources
        )

        let enrichment = try enricher.enrichment(of: XCTUnwrap(report.callGraph))

        XCTAssertEqual(enrichment.skippedDocuments, [])
        XCTAssertEqual(edges(in: enrichment.graph), [
            "Cart.add -> checked index added",
            "Cart.new -> start index added",
            "checked -> ?min index added",
            "run -> ?len index added",
            "run -> ?new index added",
            "run -> Cart.add index added",
            "run -> Cart.new index added"
        ])
        XCTAssertEqual(try enricher.enrich(XCTUnwrap(report.callGraph), sourceFiles: ["ignored"]), enrichment.graph)
    }

    /// A document whose text has moved since it was indexed is skipped, and one without text is reported.
    func testAStaleDocumentIsSkipped() throws {
        var sources = try cartSources()
        let lib = cartRoot + "/src/lib.rs"
        sources[lib] = "\n" + (sources[lib] ?? "")
        let report = try analyze(sources.map { ($0.key, .rust, $0.value) })
        let graph = try XCTUnwrap(report.callGraph)
        let util = cartRoot + "/src/util.rs"
        var withoutUtil = sources
        withoutUtil[util] = nil

        let enrichment = try SCIPCallGraphEnricher(
            indexes: [.init(data: fixture("rust-cart/index.scip"), root: cartRoot)],
            sources: withoutUtil
        ).enrichment(of: graph)

        XCTAssertEqual(enrichment.skippedDocuments, [
            .init(path: lib, reason: .stale),
            .init(path: util, reason: .missingSource)
        ])
        XCTAssertEqual(edges(in: enrichment.graph), edges(in: graph))
    }

    /// Calls are read only from the Go and Rust syntax an index's ranges must match, so a document in any other
    /// language is skipped and reported, and the graph keeps its own edges.
    func testADocumentInAnotherLanguageIsSkippedAsUnsupported() throws {
        let path = "web/app.ts"
        let source = "function save() {}\nfunction run() { save(); }\n"
        let report = try analyze([(path, .typescript, source)])
        let graph = try XCTUnwrap(report.callGraph)
        let save = "scip-typescript npm app 1.0.0 `app.ts`/save()."
        let run = "scip-typescript npm app 1.0.0 `app.ts`/run()."
        let index = testIndex([(path: path, occurrences: [
            TestOccurrence(range: [0, 9, 13], symbol: save, definition: true),
            TestOccurrence(range: [1, 9, 12], symbol: run, definition: true),
            TestOccurrence(range: [1, 17, 21], symbol: save)
        ])])

        let enrichment = try SCIPCallGraphEnricher(indexes: [.init(data: index)], sources: [path: source])
            .enrichment(of: graph)

        XCTAssertEqual(enrichment.skippedDocuments, [.init(path: path, reason: .unsupportedLanguage)])
        XCTAssertEqual(edges(in: enrichment.graph), edges(in: graph))
        XCTAssertEqual(edges(in: graph), ["run -> save direct added"])
        XCTAssertTrue(SCIPCallSyntax.supports(path: "src/lib.rs"))
        XCTAssertTrue(SCIPCallSyntax.supports(path: "app.go"))
        XCTAssertFalse(SCIPCallSyntax.supports(path: path))
        XCTAssertFalse(SCIPCallSyntax.supports(path: "README"))
        XCTAssertTrue(try SCIPCallSyntax(source: source, path: path).sites.isEmpty)
    }

    func testASkippedDefinitionDoesNotInventAnExternalCallee() throws {
        var sources = try cartSources()
        let util = cartRoot + "/src/util.rs"
        sources[util] = "\n" + (sources[util] ?? "")
        let report = try analyze(sources.map { ($0.key, .rust, $0.value) })
        let enrichment = try SCIPCallGraphEnricher(
            indexes: [.init(data: fixture("rust-cart/index.scip"), root: cartRoot)], sources: sources
        ).enrichment(of: XCTUnwrap(report.callGraph))
        XCTAssertEqual(enrichment.skippedDocuments, [.init(path: util, reason: .stale)])
        XCTAssertTrue(edges(in: enrichment.graph).contains("Cart.new -> start direct added"))
        XCTAssertFalse(edges(in: enrichment.graph).contains { $0.contains("-> ?start") || $0.contains("-> ?checked") })
    }

    func testRealGoIndexResolvesTheGenericCall() throws {
        let paths = ["app.go", "store/store.go"]
        let sources = try Dictionary(uniqueKeysWithValues: paths.map { path in
            let source = try XCTUnwrap(String(bytes: fixture("go-calls/" + path), encoding: .utf8))
            return (path, source)
        })
        let report = try analyze(sources.map { ($0.key, .go, $0.value) })
        let enriched = try SCIPCallGraphEnricher(
            indexes: [.init(data: fixture("go-calls/index.scip"))],
            sources: sources
        )
        .enrichment(of: XCTUnwrap(report.callGraph))
        XCTAssertEqual(enriched.skippedDocuments, [])
        XCTAssertEqual(edges(in: enriched.graph), ["Run -> Pick index retained"])
    }

    func testCommentsBetweenCalleeAndArgumentsPreserveSameNamedCalls() throws {
        let source = """
        mod local {
            pub fn spin_loop() {}
        }
        fn run() {
            local::spin_loop();
            std::hint::spin_loop /* backend */ ();
        }
        """
        let path = "src/lib.rs"
        let report = try analyze([(path, .rust, source)])
        let internalSymbol = "scip-rust-analyzer cargo example v1 lib/local/spin_loop()."
        let externalSymbol = "scip-rust-analyzer cargo core v1 lib/hint/spin_loop()."
        let index = testIndex([(path: path, occurrences: [
            TestOccurrence(range: [1, 11, 20], symbol: internalSymbol, definition: true),
            TestOccurrence(range: [4, 11, 20], symbol: internalSymbol),
            TestOccurrence(range: [5, 15, 24], symbol: externalSymbol)
        ])])
        let enriched = try SCIPCallGraphEnricher(indexes: [.init(data: index)], sources: [path: source])
            .enrichment(of: XCTUnwrap(report.callGraph))
        XCTAssertEqual(
            edges(in: enriched.graph),
            ["run -> ?spin_loop index added", "run -> local.spin_loop index added"]
        )
    }

    func testRustIndexedCallsPreserveRealLibAndMainNamespaces() throws {
        let path = "src/lib.rs"
        let source = """
        mod lib { pub fn save() {} }
        mod main { pub fn save() {} }
        fn library() { crate::lib::save(); }
        fn binary() { crate::main::save(); }
        fn stale() { crate::lib::save(); }
        """
        let lib = "rust-analyzer cargo app 1 lib/lib/save()."
        let main = "rust-analyzer cargo app 1 main/main/save()."
        let index = testIndex([(path: path, occurrences: [
            TestOccurrence(range: [0, 17, 21], symbol: lib, definition: true),
            TestOccurrence(range: [1, 18, 22], symbol: main, definition: true),
            TestOccurrence(range: [2, 27, 31], symbol: lib),
            TestOccurrence(range: [3, 27, 31], symbol: main),
            TestOccurrence(range: [4, 25, 29], symbol: main)
        ])])
        let report = try analyze([(path, .rust, source)])
        let enriched = try SCIPCallGraphEnricher(indexes: [.init(data: index)], sources: [path: source])
            .enrichment(of: XCTUnwrap(report.callGraph))
        XCTAssertEqual(edges(in: enriched.graph), [
            "binary -> main.save index added", "library -> lib.save index added", "stale -> lib.save direct added"
        ])
    }

    func testReferenceSpellingMustMatchEvenWhenDefinitionsStillMatch() throws {
        let source = """
        fn foo() {}
        fn bar() {}
        fn run() { bar(); }
        """
        let path = "src/lib.rs"
        let symbol = "scip-rust-analyzer cargo example v1 lib/foo()."
        let index = testIndex([(path: path, occurrences: [
            TestOccurrence(range: [0, 3, 6], symbol: symbol, definition: true),
            TestOccurrence(range: [2, 11, 14], symbol: symbol)
        ])])
        let report = try analyze([(path, .rust, source)])
        let enriched = try SCIPCallGraphEnricher(indexes: [.init(data: index)], sources: [path: source])
            .enrichment(of: XCTUnwrap(report.callGraph))
        XCTAssertEqual(edges(in: enriched.graph), ["run -> bar direct added"])
    }

    func testIndexedCallPreservesSameNamedCallInsideMacroTokens() throws {
        let path = "src/lib.rs"
        let source = """
        mod local { pub fn save() {} }
        fn run() {
            local::save();
            wrapper!(remote::save());
        }
        """
        let symbol = "scip-rust-analyzer cargo example v1 lib/local/save()."
        let index = testIndex([(path: path, occurrences: [
            TestOccurrence(range: [0, 19, 23], symbol: symbol, definition: true),
            TestOccurrence(range: [2, 11, 15], symbol: symbol)
        ])])
        let report = try analyze([(path, .rust, source)])
        let enrichment = try SCIPCallGraphEnricher(indexes: [.init(data: index)], sources: [path: source])
            .enrichment(of: XCTUnwrap(report.callGraph))
        XCTAssertEqual(edges(in: enrichment.graph), ["run -> ?save - added", "run -> local.save index added"])
    }

    /// A scip-go index, written by hand in its symbol syntax: calls through a package alias and type arguments,
    /// which the heuristics leave unresolved without the package's import path, resolve to the functions they name,
    /// and a function value that is not called adds nothing. The index knows only the target revision, so the calls
    /// it adds are retained, as the compiler index's are.
    func testAGoIndexResolvesCallsTheHeuristicsCannot() throws {
        let store = """
        package store

        func Save(n int) {}

        func Pick[T any](v T) T { return v }
        """
        let main = """
        package app

        import s "example.org/app/store"

        func Save(n int) {}

        func Run() {
        \ts.Save(1)
        \t_ = s.Pick[int](2)
        \tf := s.Save
        \t_ = f
        }
        """
        let report = try analyze([("store/store.go", .go, store), ("app/app.go", .go, main)])
        let graph = try XCTUnwrap(report.callGraph)
        let save = "scip-go gomod example.org/app v1 `example.org/app/store`/Save()."
        let pick = "scip-go gomod example.org/app v1 `example.org/app/store`/Pick()."
        let run = "scip-go gomod example.org/app v1 `example.org/app/app`/Run()."
        let local = "scip-go gomod example.org/app v1 `example.org/app/app`/Save()."
        let index = testIndex([
            (path: "store/store.go", occurrences: [
                TestOccurrence(range: [2, 5, 9], symbol: save, definition: true),
                TestOccurrence(range: [4, 5, 9], symbol: pick, definition: true)
            ]),
            (path: "app/app.go", occurrences: [
                TestOccurrence(range: [4, 5, 9], symbol: local, definition: true),
                TestOccurrence(range: [6, 5, 8], symbol: run, definition: true),
                TestOccurrence(range: [7, 3, 7], symbol: save),
                TestOccurrence(range: [8, 7, 11], symbol: pick),
                TestOccurrence(range: [9, 8, 12], symbol: save),
                TestOccurrence(range: [9, 0, 1], symbol: "local 1")
            ])
        ])

        let enriched = try SCIPCallGraphEnricher(indexes: [.init(data: index)], sources: [
            "store/store.go": store, "app/app.go": main
        ]).enrich(graph, sourceFiles: [])

        XCTAssertFalse(edges(in: graph).contains { $0.contains(" index ") })
        XCTAssertEqual(edges(in: enriched), [
            "Run -> Pick index retained",
            "Run -> Save index retained"
        ])
        let runNode = try XCTUnwrap(enriched.nodes.first { $0.name.hasPrefix("Run") })
        let callees = Set(enriched.edges.filter { $0.caller == runNode.id }.map(\.callee))
        let saveNode = try XCTUnwrap(enriched.nodes.first { $0.name.hasPrefix("Save") && $0.path == "store/store.go" })
        XCTAssertTrue(callees.contains(saveNode.id), "the store's Save, not the local one")
    }

    /// Positions in UTF-8, in UTF-16, and in an unspecified encoding that only UTF-16 reads place occurrences past
    /// non-ASCII text; a definition that locates no node of its name makes its calls uncertain, which keeps the
    /// heuristic edge of that name.
    func testEncodingsAndUnlocatedDefinitions() throws {
        let source = """
        package app

        /* é */ func Helper() {}

        func Run() {
        \t_ = "é"; Helper()
        \tShadow()
        }

        var Shadow = func() {}
        """
        let report = try analyze([("app.go", .go, source)])
        let graph = try XCTUnwrap(report.callGraph)
        let helper = "scip-go gomod m v1 m/Helper()."
        let shadow = "scip-go gomod m v1 m/Shadow()."
        func index(_ encoding: UInt64?, definition: Int32, reference: Int32) -> Data {
            testIndex([(path: "app.go", occurrences: [
                TestOccurrence(range: [2, definition, definition + 6], symbol: helper, definition: true),
                TestOccurrence(range: [5, reference, reference + 6], symbol: helper),
                TestOccurrence(range: [9, 4, 10], symbol: shadow, definition: true),
                TestOccurrence(range: [6, 1, 7], symbol: shadow)
            ])], encoding: encoding)
        }

        XCTAssertEqual(edges(in: graph), ["Run -> ?Shadow - added", "Run -> Helper direct added"])
        for data in [
            index(1, definition: 14, reference: 11),
            index(2, definition: 13, reference: 10),
            index(nil, definition: 13, reference: 10)
        ] {
            let enriched = try SCIPCallGraphEnricher(indexes: [.init(data: data)], sources: ["app.go": source])
                .enrich(graph, sourceFiles: [])
            XCTAssertEqual(edges(in: enriched), ["Run -> ?Shadow - added", "Run -> Helper index added"])
        }
    }

    /// A call from a nested function belongs to the innermost function that holds it, and a callee outside the
    /// graph's files that the graph has no external node for gets one.
    func testNestedCallersAndNewExternalCallees() throws {
        let source = """
        pub fn outer(v: Vec<u8>) -> Vec<u8> {
            fn inner(v: Vec<u8>) -> Vec<u8> { v.clone() }
            inner(v)
        }
        """
        let full = try XCTUnwrap(analyze([("src/lib.rs", .rust, source)]).callGraph)
        let internalIDs = Set(full.nodes.filter { !$0.external }.map(\.id))
        let graph = CallGraph(
            nodes: full.nodes.filter { internalIDs.contains($0.id) },
            edges: full.edges.filter { internalIDs.contains($0.callee) }
        )
        let symbol = "rust-analyzer cargo cart 0.1.0 lib/"
        let clone = "rust-analyzer cargo alloc 1.0.0 vec/impl#[`Vec<T, A>`][Clone]clone()."
        let index = testIndex([(path: "src/lib.rs", occurrences: [
            TestOccurrence(range: [0, 7, 12], symbol: symbol + "outer().", definition: true),
            TestOccurrence(range: [1, 7, 12], symbol: symbol + "outer().inner().", definition: true),
            TestOccurrence(range: [1, 40, 45], symbol: clone),
            TestOccurrence(range: [2, 4, 9], symbol: symbol + "outer().inner().")
        ])])
        XCTAssertEqual(edges(in: graph), ["outer -> inner direct added"])

        let enriched = try SCIPCallGraphEnricher(indexes: [.init(data: index)], sources: ["src/lib.rs": source])
            .enrich(graph, sourceFiles: [])

        XCTAssertEqual(edges(in: enriched), ["inner -> ?clone index retained", "outer -> inner index added"])
        let external = try XCTUnwrap(enriched.nodes.first { $0.external })
        XCTAssertEqual(external.id, StableID(namespace: "external-call-node", components: ["clone"]))
    }

    func testPathsJoinTheirRoot() {
        XCTAssertEqual(SCIPCallGraphEnricher.path("", "src/lib.rs"), "src/lib.rs")
        XCTAssertEqual(SCIPCallGraphEnricher.path("./crates/cart/", "./src/lib.rs"), "crates/cart/src/lib.rs")
        XCTAssertEqual(SCIPCallGraphEnricher.path(".", "a.go"), "a.go")
    }

    func testAMalformedIndexThrows() throws {
        let report = try analyze([("a.go", .go, "package a\n\nfunc A() {}\n")])
        XCTAssertThrowsError(try SCIPCallGraphEnricher(indexes: [.init(data: Data([0x0B]))], sources: [:])
            .enrich(XCTUnwrap(report.callGraph), sourceFiles: []))
    }

    // MARK: - Support

    private func fixture(_ path: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures", withExtension: nil))
        return try Data(contentsOf: url.appendingPathComponent(path))
    }

    /// The fixture crate's sources, by their path below `cartRoot`.
    private func cartSources() throws -> [String: String] {
        var sources: [String: String] = [:]
        for file in ["src/lib.rs", "src/util.rs"] {
            sources[cartRoot + "/" + file] = try XCTUnwrap(String(bytes: fixture("rust-cart/" + file), encoding: .utf8))
        }
        return sources
    }

    /// The report of adding every file at the target revision.
    private func analyze(_ files: [(path: String, language: SourceLanguage, text: String)]) throws
        -> RevisionFlowDeltaReport
    {
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: RevisionIdentity("base"),
            target: target,
            files: files.sorted { $0.path < $1.path }.map { file in
                FileComparison(
                    old: nil,
                    new: SourceSnapshot(path: file.path, revision: target, language: file.language, text: file.text)
                )
            }
        ))
    }

    /// Each edge as `caller -> callee resolution state`, sorted, a node by its name without parameters and an
    /// external callee as `?name`.
    private func edges(in graph: CallGraph?) -> [String] {
        guard let graph else { return [] }
        let nodes = Dictionary(graph.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return graph.edges.map { edge in
            func name(_ id: StableID) -> String {
                guard let node = nodes[id] else { return "<missing>" }
                let short = String(node.name.prefix { $0 != "(" })
                return node.external ? "?" + short : short
            }
            return "\(name(edge.caller)) -> \(name(edge.callee)) \(edge.resolution?.rawValue ?? "-") \(edge.state.rawValue)"
        }.sorted()
    }
}
