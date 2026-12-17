@testable import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// What keeps `CallGraphBuilder` from resolving a call to a callable that cannot be its callee: arguments that the
/// callable cannot take, common names, nested types that share a name, local bindings, imports from elsewhere,
/// modules the caller does not import, and a method that calls another type's method of its own name.
final class CallGraphPrecisionTests: XCTestCase {
    // MARK: Arguments

    func testSwiftArgumentsMustFitEvenTheOnlyCandidate() throws {
        let report = try analyzeMembers([
            added("Sources/App/Drawer.swift", .swift, """
            final class Graph {
                static func relocate(for event: Int) -> Int? { nil }
                func arrange(_ graph: Int, using engine: Int = 0) {}
                func relink(to target: Int) {
                    self.relocate(to: target)
                }
            }
            final class Ledger {
                func memoize(_ key: String, facts: Int, cost: Int) {}
            }
            func tally(_ value: Int) {}
            func moves(path: Path) { path.relocate(to: 1) }
            func memoizes(seen: Set<Int>) { seen.memoize(1) }
            func arranges() { let engine = input; engine.arrange(1) }
            func talliesByLabel() { tally(value: 1) }
            func tallies() { tally(1) }
            """)
        ])

        XCTAssertEqual(
            callEdges(in: report, from: ["moves", "memoizes", "arranges", "talliesByLabel", "tallies", "Graph.relink"]),
            [
                "Graph.relink -> ?relocate - added",
                "arranges -> Graph.arrange name added",
                "memoizes -> ?memoize - added",
                "moves -> ?relocate - added",
                "tallies -> tally direct added",
                "talliesByLabel -> ?tally - added"
            ]
        )
    }

    func testSwiftArgumentsSkipDefaultsFillVariadicsAndTrailingClosures() throws {
        let report = try analyzeMembers([
            added("Sources/App/Planner.swift", .swift, """
            struct Planner {
                func schedule(_ job: Int, after delay: Int = 0, then body: () -> Void) {}
                func gather(_ values: Int..., into sink: Int) {}
                func observe(_ name: String, handler: (Int) -> Void) {}
                func skipsADefault() { schedule(1) {} }
                func passesEveryLabel() { schedule(1, after: 2, then: {}) }
                func missesAnArgument() { schedule(after: 2) {} }
                func gathersSeveral() { gather(1, 2, 3, into: 4) }
                func gathersNone() { gather(into: 4) }
                func observesWithAClosure() { observe("x") { _ in } }
                func observesWithALabel() { observe("x", handler: { _ in }) }
                func observesWithoutAName() { observe { _ in } }
                func describe(of value: Int) -> String { "" }
                func refersByLabel() { _ = [1].map(describe(of:)) }
                func compare(_ strict: Bool = 1 < 2, by key: Int = 0) {}
                func comparesByDefault() { compare() }
            }
            """)
        ])

        let edges = callEdges(in: report.callGraph).filter { $0.hasPrefix("Planner.") }
        XCTAssertEqual(edges, [
            "Planner.comparesByDefault -> Planner.compare receiver added",
            "Planner.gathersNone -> Planner.gather receiver added",
            "Planner.gathersSeveral -> Planner.gather receiver added",
            "Planner.missesAnArgument -> ?schedule - added",
            "Planner.observesWithAClosure -> Planner.observe receiver added",
            "Planner.observesWithALabel -> Planner.observe receiver added",
            "Planner.observesWithoutAName -> ?observe - added",
            "Planner.passesEveryLabel -> Planner.schedule receiver added",
            "Planner.refersByLabel -> ?map - added",
            "Planner.refersByLabel -> Planner.describe receiver added",
            "Planner.skipsADefault -> Planner.schedule receiver added"
        ])
    }

    func testSwiftParametersReadDefaultsAndVariadicsFromTheDeclaration() {
        let parameters = CallGraphBuilder.swiftParameters(
            ofQualifiedName: "A.f(<T: Equatable>,_ a: T,b: Int,_ rest: Int...,content: () -> Void)",
            header: [
                "@", "available", "(", "macOS", "10", ",", "*", ")", "static", "func", "<", "T", ":", "Equatable", ">",
                "(", "_", "a", ":", "T", ",", "b", ":", "Int", "=", "0", ",", "_", "rest", ":", "Int", "...", ",",
                "@", "ViewBuilder", "content", ":", "(", ")", "->", "Void", ")", "->", "Int"
            ]
        )

        XCTAssertEqual(parameters, [
            CallParameter(label: "_"),
            CallParameter(label: "b", isDefaulted: true),
            CallParameter(label: "_", isVariadic: true),
            CallParameter(label: "content")
        ])
        let labels = CallLabels(arguments: ["_", "_", "_"], trailingClosures: [nil])
        XCTAssertTrue(labels.accepts(parameters ?? []))
        XCTAssertFalse(CallLabels(arguments: ["b"], trailingClosures: [nil]).accepts(parameters ?? []))
    }

    func testDefaultValuesMayCompareAndParameterTypesMayTakeFunctions() {
        func defaults(_ header: String) -> [Bool]? {
            CallGraphBuilder.defaultedParameters(inHeader: header.split(separator: " ").map(String.init))
        }

        XCTAssertEqual(defaults("func ( _ strict : Bool = 1 < 2 , by key : Int ) -> Bool"), [true, false])
        XCTAssertEqual(defaults("func ( _ strict : Bool = 2 > 1 , by key : Int = 0 )"), [true, true])
        XCTAssertEqual(defaults("func ( map : Dictionary < Int , Int > = [ : ] , other : Int )"), [true, false])
        XCTAssertEqual(
            CallGraphBuilder.parameterClause(ofQualifiedName: "f(g: Foo<(A) -> B, C>,h: Int)"),
            ["g: Foo<(A) -> B, C>", "h: Int"]
        )
    }

    func testLabelMatchingStaysFastWithManyDefaultedParameters() {
        // Forty defaulted unlabeled parameters before `z:`: trying every way to skip them would never finish.
        let parameters = Array(repeating: CallParameter(label: "_", isDefaulted: true), count: 40)
            + [CallParameter(label: "z")]
        let unlabeled = Array(repeating: "_", count: 20)
        let matched = expectation(description: "the labels are matched")
        DispatchQueue.global().async {
            XCTAssertFalse(CallLabels(arguments: unlabeled + ["q"]).accepts(parameters))
            XCTAssertTrue(CallLabels(arguments: unlabeled + ["z"]).accepts(parameters))
            XCTAssertTrue(CallLabels(arguments: ["z"]).accepts(parameters))
            matched.fulfill()
        }
        wait(for: [matched], timeout: 10)
    }

    func testGoArgumentCountsMustFit() throws {
        let report = try analyzeMembers([
            added("app/store.go", .go, """
            package app

            type Store struct{}

            func (s *Store) Put(key string, value int) {}

            func (s *Store) Logf(format string, args ...any) {}

            func pair() (string, int) { return "", 0 }

            func putsBoth(store *Store) { store.Put("a", 1) }

            func putsOne(store *Store) { store.Put("a") }

            func logsNone(store *Store) { store.Logf("x") }

            func logsSeveral(store *Store) { store.Logf("x", 1, 2) }

            func logsASlice(store *Store, xs []any) { store.Logf("x", xs...) }

            func putsAPair(store *Store) { store.Put(pair()) }
            """)
        ])

        XCTAssertEqual(
            callEdges(in: report, from: ["putsBoth", "putsOne", "logsNone", "logsSeveral", "logsASlice", "putsAPair"]),
            [
                "logsASlice -> *Store.Logf receiver added",
                "logsNone -> *Store.Logf receiver added",
                "logsSeveral -> *Store.Logf receiver added",
                "putsAPair -> *Store.Put receiver added",
                "putsAPair -> pair direct added",
                "putsBoth -> *Store.Put receiver added",
                "putsOne -> ?Put - added"
            ]
        )
    }

    // MARK: Common names

    func testCommonCallNamesNeverResolveByName() throws {
        let report = try analyzeMembers([
            added("Sources/App/Cache.swift", .swift, """
            final class Cache {
                func insert(_ key: Int) {}
                func move(to place: Int) {}
            }
            func fill(seen: Set<Int>, path: Path) {
                seen.insert(1)
                path.move(to: 2)
            }
            func store(cache: Cache) { cache.insert(1) }
            """),
            added("web/list.ts", .typescript, """
            class Finder { find(x) {} }
            function search(items) { items.find(1) }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["fill", "store", "search"]), [
            "fill -> ?insert - added",
            "fill -> ?move - added",
            "search -> ?find - added",
            "store -> Cache.insert receiver added"
        ])
        XCTAssertTrue(CallResolver.isCommonCallName("compactMap", family: .swift))
        XCTAssertTrue(CallResolver.isCommonCallName("Filter", family: .swift))
        XCTAssertFalse(CallResolver.isCommonCallName("memoize", family: .swift))
        // Rust's standard names say nothing in Rust alone.
        XCTAssertTrue(CallResolver.isCommonCallName("unwrap_or", family: .rust))
        XCTAssertFalse(CallResolver.isCommonCallName("unwrap_or", family: .swift))
    }

    func testACommonNameResolvesByNameWhenItsLabelsNameEveryParameter() throws {
        let report = try analyzeMembers([
            added("Sources/App/Report.swift", .swift, """
            struct Report {
                func with(concerns: [Int]) -> Report { self }
                func insert(_ key: Int, facts: Int) {}
                func merge(_ other: Report, keeping: Bool = true) {}
                func remove(at index: Int) {}
                func filter(by key: Int, keeping: Bool) {}
            }
            func regroup() {
                let current = 0, keys = 0, list = [0]
                current.with(concerns: list)
                keys.insert(1, facts: 2)
                current.merge(current, keeping: false)
                current.merge(current)
                keys.remove(at: 0)
                keys.filter(by: 1) { _ in true }
            }
            """)
        ])

        // `merge(_:)` leaves a parameter out, `remove(at:)` labels by a preposition that `Array.remove(at:)` shares,
        // and `filter(by:_:)` passes a trailing closure.
        XCTAssertEqual(callEdges(in: report, from: ["regroup"]), [
            "regroup -> ?filter - added",
            "regroup -> ?merge - added",
            "regroup -> ?remove - added",
            "regroup -> Report.insert name added",
            "regroup -> Report.merge name added",
            "regroup -> Report.with name added"
        ])
    }

    // MARK: Nested types

    func testNestedTypesWithTheSameNameNeverShareCallees() throws {
        let report = try analyzeMembers([
            added("Sources/App/Foo.swift", .swift, """
            struct FooView {
                struct Coordinator {
                    func reset() {}
                    func run() {
                        update()
                        self.refresh()
                        Coordinator.make()
                        reset()
                        BarView.Coordinator.make()
                    }
                }
                struct Other {
                    func run() { Coordinator.make() }
                }
            }
            """),
            added("Sources/App/Bar.swift", .swift, """
            struct BarView {
                struct Coordinator {
                    func update() {}
                    func refresh() {}
                    static func make() {}
                }
            }
            extension FooView.Coordinator {
                static func make() {}
            }
            func boot() { Coordinator.make() }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["FooView.Coordinator.run", "FooView.Other.run", "boot"]), [
            "FooView.Coordinator.run -> ?refresh - added",
            "FooView.Coordinator.run -> ?update - added",
            "FooView.Coordinator.run -> BarView.Coordinator.make receiver added",
            "FooView.Coordinator.run -> FooView.Coordinator.make receiver added",
            "FooView.Coordinator.run -> FooView.Coordinator.reset receiver added",
            "FooView.Other.run -> FooView.Coordinator.make receiver added",
            "boot -> ?make - added"
        ])
    }

    // MARK: Local bindings

    func testNonSwiftLocalBindingsShadowFreeFunctions() throws {
        let report = try analyzeMembers([
            added("app/server.go", .go, """
            package app

            func handler() {}

            func serve(handlers map[string]func(), k string) {
                handler := handlers[k]
                handler()
            }

            func ping() { handler() }
            """),
            added("src/form.ts", .typescript, """
            function save() {}
            function submit(props) {
                const { save } = props;
                save();
            }
            function tap(items) {
                items.forEach((save) => save());
            }
            function commit() { save() }
            """),
            added("app/jobs.py", .python, """
            def job():
                pass

            def work(jobs, lock):
                for job in jobs:
                    job()
                with lock as job:
                    job()

            def guard():
                try:
                    pass
                except Exception as job:
                    job()

            def kick():
                job()
            """)
        ])

        XCTAssertEqual(
            callEdges(in: report, from: ["serve", "ping", "submit", "tap", "commit", "work", "guard", "kick"]),
            [
                "commit -> save direct added",
                "guard -> ?job - added",
                "kick -> job direct added",
                "ping -> handler direct added",
                "serve -> ?handler - added",
                "submit -> ?save - added",
                "tap -> ?forEach - added",
                "work -> ?job - added"
            ]
        )
    }

    func testScriptBindingsIncludeDestructuringAndNestedParameters() throws {
        let body = try XCTUnwrap(analyzeMembers([
            added("src/a.ts", .typescript, """
            function run(props) {
                const { save, load: fetch, deep: { inner }, keep = make() } = props;
                let [first, ...rest] = list;
                const cb = (alpha, { beta }) => alpha;
                const one = gamma => gamma;
                for (const item of items) {}
                try {} catch (err) {}
            }
            """)
        ]).files.first?.entityChanges.first { $0.new?.name == "run" }?.new)

        XCTAssertEqual(CallResolver.localBindings(in: body.body, language: .typescript), [
            "alpha", "beta", "cb", "err", "fetch", "first", "gamma", "inner", "item", "keep", "one", "rest", "save"
        ])
    }

    // MARK: Imports and modules

    func testScriptImportsResolveOnlyToTheImportedFile() throws {
        let report = try analyzeMembers([
            added("src/box.ts", .typescript, """
            import { helper } from 'lodash';
            import { format, tidy as clean } from './util';
            import { mend } from '../lib';
            import { stamp } from './stamp.js';

            function run() {
                helper();
                format();
                clean();
                mend();
                stamp();
            }
            """),
            added("src/util.ts", .typescript, """
            export function helper() {}
            export function format() {}
            export function tidy() {}
            """),
            added("src/other/util.ts", .typescript, """
            export function format() {}
            """),
            added("lib/index.ts", .typescript, "export function mend() {}"),
            added("src/stamp.ts", .typescript, "export function stamp() {}"),
            added("src/elsewhere.ts", .typescript, "export function stamp() {}")
        ])

        XCTAssertEqual(callEdges(in: report, from: ["run"]), [
            "run -> ?helper - added",
            "run -> format direct added",
            "run -> mend direct added",
            "run -> stamp direct added",
            "run -> tidy direct added"
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let paths = Set(graph.edges.compactMap { edge in
            graph.nodes.first { $0.id == edge.callee && !$0.external }?.path
        })
        XCTAssertEqual(paths, ["src/util.ts", "lib/index.ts", "src/stamp.ts"])
    }

    func testSwiftFreeFunctionsResolveOnlyInTheCallersModuleOrAnImportedOne() throws {
        let report = try analyzeMembers([
            added("Sources/App/Frame.swift", .swift, """
            struct Frame {
                func run() {
                    arrange()
                    settle()
                }
            }
            """),
            added("Sources/App/Settle.swift", .swift, "func settle() {}"),
            added("Sources/Other/Free.swift", .swift, "func arrange() {}"),
            added("Sources/Client/Client.swift", .swift, "import Other\n\nfunc start() { arrange() }"),
            added("Tests/AppTests/FrameTests.swift", .swift, "@testable import App\n\nfunc testSettle() { settle() }"),
            added("Scripts/one.swift", .swift, "func sweep() { polish() }"),
            added("Tools/two.swift", .swift, "func polish() {}")
        ])

        XCTAssertEqual(callEdges(in: report, from: ["Frame.run", "start", "testSettle", "sweep"]), [
            "Frame.run -> ?arrange - added",
            "Frame.run -> settle direct added",
            "start -> arrange direct added",
            "sweep -> polish direct added",
            "testSettle -> settle direct added"
        ])
    }

    func testPythonAndGoImportAliasesNameTheirModules() throws {
        let report = try analyzeMembers([
            added("pkg/helpers.py", .python, "def compute():\n    return 1\n"),
            added("pkg/shop.py", .python, "import helpers as h\n\n\ndef run():\n    h.compute()\n"),
            added("util/util.go", .go, "package util\n\nfunc Helper() {}\n"),
            added("app/app.go", .go, "package app\n\nimport u \"example.com/x/util\"\n\nfunc Start() { u.Helper() }\n")
        ], goPackages: ["util/util.go": "example.com/x/util"])

        XCTAssertEqual(callEdges(in: report, from: ["run", "Start"]), [
            "Start -> Helper direct added",
            "run -> compute direct added"
        ])
    }

    func testPythonFromImportsResolveOnlyToTheImportedModule() throws {
        let report = try analyzeMembers([
            added("app/util.py", .python, "def tidy(x):\n    return x\n"),
            added("lib/util.py", .python, "def tidy(x):\n    return x\n"),
            added("app/pkg/__init__.py", .python, "def boot():\n    pass\n"),
            added("app/pkg/core.py", .python, "def spin():\n    pass\n"),
            added("other/core.py", .python, "def spin():\n    pass\n"),
            added("tools/helpers.py", .python, "def shine():\n    pass\n\n\ndef buff():\n    pass\n"),
            added("misc/tools.py", .python, "def polish():\n    pass\n"),
            added("app/pkg/sub/run.py", .python, """
            from ..core import spin
            from .. import boot
            from app.util import tidy
            from vendor.tools import polish
            from helpers import (
                shine,
                buff as rub,
            )


            def main():
                spin()
                boot()
                tidy(1)
                polish()
                shine()
                rub()
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["main"]), [
            "main -> ?polish - added",
            "main -> boot direct added",
            "main -> buff direct added",
            "main -> shine direct added",
            "main -> spin direct added",
            "main -> tidy direct added"
        ])
        let graph = try XCTUnwrap(report.callGraph)
        let paths = Set(graph.edges.compactMap { edge in
            graph.nodes.first { $0.id == edge.callee && !$0.external }?.path
        })
        XCTAssertEqual(paths, ["app/pkg/core.py", "app/pkg/__init__.py", "app/util.py", "tools/helpers.py"])
        let topLevel = try analyzeMembers([added("__init__.py", .python, "def boot(): pass")])
        let index = MemberIndex(files: topLevel.files)
        let scope = MemberScope(path: "run.py", family: .python, side: .target)
        XCTAssertEqual(
            index.pythonModulePaths("..", from: scope).map(\.path),
            ["__init__.py"],
            "a relative module above the top level stays at the top level"
        )
    }

    // MARK: Self-loops

    func testANameOnlyCallNeverLoopsBackToItsCaller() throws {
        let report = try analyzeMembers([
            added("Sources/App/Pump.swift", .swift, """
            final class Pump {
                func drain() {
                    queue.drain()
                }
                func flush() {
                    self.flush()
                }
            }
            func countdown(_ n: Int) { countdown(n - 1) }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["Pump.drain", "Pump.flush", "countdown"]), [
            "Pump.drain -> ?drain - added",
            "Pump.flush -> Pump.flush receiver added",
            "countdown -> countdown direct added"
        ])
    }

    // MARK: Support

    private func added(_ path: String, _ language: SourceLanguage, _ source: String) -> MemberSource {
        (path: path, language: language, old: "", new: source + "\n")
    }
}
