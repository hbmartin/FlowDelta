@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class PR65PythonSwiftTests: XCTestCase {
    // MARK: - Script replay cache

    func testReplayCacheSharesResultsThatIgnoreTheCallPath() throws {
        // Each helper calls the one below from two sites, so keying every replay by its call path took 2^12 replays
        // and over 25,000 visits; sharing them takes under 200.
        let helpers = (1 ... 12).map { "function h\($0)() { h\($0 - 1)(); h\($0 - 1)(); }" }.joined(separator: "\n")
        let result = try replay("""
        async function run() {
            let item = new Slow();
            function* unused() { yield 0; }
            function h0() { item = new Fast(); }
            \(helpers)
            h12();
        }
        """, visitLimit: 2000)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.continues)
        XCTAssertTrue(result.writes.contains("Fast"))
    }

    func testFactoryReplayAtSameCallSiteConsumesNoAdditionalVisits() throws {
        let (body, flow) = try PR60Script.fixture("""
        function run() {
            async function* gen() { yield 0; }
            function make() { return gen(); }
            make();
            make();
        }
        """)
        let factory = try XCTUnwrap(body.descendants.first {
            $0.kind == "function_declaration" && $0.firstChild(fieldName: "name")?.text == "make"
        })
        let calls = body.descendants.filter { $0.kind == "call_expression" && $0.text == "make()" }
        let firstCall = try XCTUnwrap(calls.first)
        let secondCall = try XCTUnwrap(calls.dropFirst().first)
        let state = ScriptInvocationEffects.State(values: [:])
        var context = ScriptInvocationEffects.Context(active: [], mode: .completion, callSites: [firstCall.id])
        var replay = ScriptInvocationEffects(flow: flow, node: firstCall, atEntry: true)

        let initialVisits = replay.remainingVisits
        let first = replay.run(factory, parameters: [:], from: state, context: context)
        let remainingAfterFirst = replay.remainingVisits
        XCTAssertLessThan(remainingAfterFirst, initialVisits)
        let iterator = try XCTUnwrap(first.compactMap(\.returnedIterator).first)

        let repeated = replay.run(factory, parameters: [:], from: state, context: context)
        let remainingAfterRepeat = replay.remainingVisits
        XCTAssertEqual(remainingAfterRepeat, remainingAfterFirst, "A cache hit should consume no visits")
        XCTAssertEqual(repeated.compactMap(\.returnedIterator), [iterator])

        context.callSites = [secondCall.id]
        let distinct = replay.run(factory, parameters: [:], from: state, context: context)
        XCTAssertLessThan(replay.remainingVisits, remainingAfterRepeat)
        XCTAssertNotEqual(try XCTUnwrap(distinct.compactMap(\.returnedIterator).first), iterator)
        XCTAssertFalse(replay.exhausted)
    }

    func testFactoryReturnsResumableIteratorAfterFinally() throws {
        // The two exits replay the same factory call in finally before the normal path creates its iterator.
        let result = try replay("""
        async function run(xs) {
            let item = new Slow();
            async function* gen() { yield 0; item = new Fast(); }
            function make() { return gen(); }
            try { if (xs) { throw 0; } } finally { make(); }
            const it = make();
            await it.next();
            await it.next();
        }
        """, visitLimit: 2000)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.contains("Fast"))
    }

    func testFactoryCallsFromDifferentSitesMakeDistinctIterators() throws {
        func fixture(_ name: String, second: String) -> String {
            """
            async function \(name)() {
                let item = new Slow();
                async function* gen() { yield 0; item = new Fast(); yield 1; }
                function make() { return gen(); }
                const first = make();
                const second = \(second);
                await first.next();
                item = new Slow();
                await second.next();
                return item.charge();
            }
            """
        }
        let report = try analyzeMembers([
            ("use.js", .javascript, "", [
                PR60Script.prelude, fixture("distinct", second: "make()"), fixture("aliased", second: "first")
            ].joined(separator: "\n"))
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["distinct", "aliased"], members: ["charge"]),
            ["aliased -> Fast.charge @ use.js", "distinct -> Slow.charge @ use.js"]
        )
    }

    // MARK: - Python decorated generators

    func testUnknownDecoratorGeneratorKeepsCallbackArgumentEffects() throws {
        let report = try analyzeMembers([("use.py", .python, "", Self.classes + """
        def deco(fn):
            def wrapper(callback):
                callback()
                return fn(callback)
            return wrapper

        @deco
        def produce(callback):
            yield 1

        def plain(callback):
            yield 1

        def swap():
            global shared
            shared = B()

        def decorated_read():
            global shared
            shared = A()
            produce(swap)
            return shared.hit()

        def plain_read():
            global shared
            shared = A()
            plain(swap)
            return shared.hit()
        """)])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["decorated_read", "plain_read"], members: ["hit"]),
            ["decorated_read -> ?hit", "plain_read -> A.hit @ use.py"]
        )
    }

    // MARK: - Python joined managers

    func testJoinedManagersKeepEveryPhaseAndCallTimeWrites() throws {
        let report = try analyzeMembers([("managers.py", .python, "", Self.classes + """
        from contextlib import contextmanager

        def wrap(fn): return fn

        @contextmanager
        def enter():
            global entry, exit
            entry = B()
            yield

        @contextmanager
        def leave():
            global entry, exit
            yield
            exit = B()

        @wrap
        def risky():
            global entry
            entry = B()
            yield

        def conditional_read(flag):
            global entry, exit
            entry = A()
            exit = A()
            selected = enter if flag else leave
            with selected():
                entry.hit()
            return exit.hit()

        def mixed_read(flag):
            global entry, exit
            entry = A()
            exit = A()
            if flag:
                selected = risky
            else:
                selected = leave
            with selected():
                entry.hit()
            return exit.hit()

        def same_read(flag):
            global entry, exit
            entry = A()
            exit = A()
            selected = leave if flag else leave
            with selected():
                entry.hit()
            return exit.hit()
        """)])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["conditional_read", "mixed_read", "same_read"], members: ["hit"]),
            [
                "conditional_read -> ?hit",
                "mixed_read -> ?hit",
                "same_read -> ?hit",
                "same_read -> A.hit @ managers.py"
            ]
        )
    }

    func testFailedManagerEntryRunsItsCleanup() throws {
        let report = try analyzeMembers([("managers.py", .python, "", Self.classes + """
        from contextlib import contextmanager

        def risky(): pass

        @contextmanager
        def guarded():
            global shared
            try:
                risky()
                yield
            finally:
                shared = B()

        @contextmanager
        def plain():
            yield

        def guarded_read():
            global shared
            shared = A()
            try:
                with guarded():
                    while True:
                        pass
            except:
                return shared.hit()

        def plain_read():
            global shared
            shared = A()
            try:
                with plain():
                    while True:
                        pass
            except:
                return shared.hit()
        """)])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["guarded_read", "plain_read"], members: ["hit"]),
            ["guarded_read -> ?hit", "plain_read -> A.hit @ managers.py"]
        )
    }

    // MARK: - Python possible global rebinds

    func testPossibleGlobalRebindInsideFunctionKeepsTheOriginalCallable() throws {
        let report = try analyzeMembers([("use.py", .python, "", Self.classes + """
        current = A()

        def log():
            global state
            state = B()

        def maybe_swap(flag):
            global log
            if flag:
                log = lambda: None

        def maybe_replace(flag):
            global current
            if flag:
                current = B()

        def run(flag):
            global state
            state = A()
            maybe_swap(flag)
            log()
            return state.hit()

        def swap_only(flag):
            global state
            state = A()
            maybe_swap(flag)
            return state.hit()

        def replaced(flag):
            maybe_replace(flag)
            return current.hit()
        """)])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["run", "swap_only", "replaced"], members: ["hit"]),
            ["replaced -> ?hit", "run -> ?hit", "swap_only -> A.hit @ use.py"]
        )
    }

    // MARK: - Python syntax recovery

    func testBrokenModuleStatementInvalidatesTheNamesItMayBind() throws {
        let report = try analyzeMembers([
            ("models.py", .python, "", """
            from implementations import Client, Intact

            class Client:
                def broken(self, :
                    pass
            """),
            ("implementations.py", .python, "", """
            class Client:
                def go(self): pass
            class Intact:
                def go(self): pass
            """),
            ("use.py", .python, "", """
            from models import Client, Intact

            def shadowed():
                Client().go()

            def intact():
                Intact().go()
            """)
        ])
        XCTAssertEqual(
            try pr53Edges(report, callers: ["shadowed", "intact"], members: ["go"]),
            ["intact -> Intact.go @ implementations.py", "shadowed -> ?go"]
        )
    }

    func testBrokenModuleStatementInvalidatesImportedBindings() throws {
        let original = MemberReceiverBindings.PythonImportBinding.symbol(module: "implementations", member: "A")
        let broken = [
            "class Alias:\n    def broken(self, :\n        pass",
            "def Alias(:\n    pass",
            "Alias = make(",
            "Alias, other = (",
            "@decorate(\nclass Alias: pass",
            "if flag:\n    Alias = B\n    def broken(:\n        pass",
            "class Broken:\n    global Alias\n    def broken(self, :\n        pass",
            "if flag:\n    from other import Alias\n    def broken(:\n        pass",
            "if flag:\n    import Alias\n    def broken(:\n        pass"
        ]
        for code in broken {
            XCTAssertNil(try moduleReceiver("Alias", after: code), code)
            XCTAssertEqual(try moduleReceiver("Other", after: code), original, code)
        }
        // Intact names, and names a broken definition binds only in its own scope, keep their values.
        for code in [
            "def broken(:\n    pass",
            "def local(:\n    Alias = B",
            "class Broken:\n    def ok(self):\n        global Other\n        Alias = B\n"
                + "    def broken(self, :\n        pass"
        ] {
            XCTAssertEqual(try moduleReceiver("Alias", after: code), original, code)
        }
    }

    // MARK: - Swift typealias walk

    func testSwiftTypealiasWalkGrowsLinearlyWithFlatErrorChildren() throws {
        let ratio = try growth(from: 500) { literals in
            let text = Self.aliasFile(literals: literals)
            let root = try XCTUnwrap(MemberImports.swiftRoot(for: text))
            XCTAssertEqual(MemberImports.aliases(in: text, from: root).map(\.name), ["Actual"])
            return { _ = MemberImports.aliases(in: text, from: root) }
        }
        // About 16. Error recovery leaves the literals as direct children of one node, and when the walk indexed
        // each child from the first, about 280.
        XCTAssertLessThan(ratio, 50, "typealias walk over 16 times as many literals took \(ratio) times as long")
    }

    func testSwiftTypealiasWalkStopsAtTheSyntaxNodeLimit() throws {
        func declarations(_ count: Int) -> String {
            "typealias Actual = Swift.Int\n" + (0 ..< count).map { "let v\($0) = \($0)\n" }.joined()
                + "typealias Last = Swift.Int\n"
        }
        let text = declarations(1000)
        let root = try XCTUnwrap(MemberImports.swiftRoot(for: text))
        XCTAssertEqual(MemberImports.aliases(in: text, from: root).map(\.name), ["Actual", "Last"])
        XCTAssertEqual(MemberImports.aliases(in: text).map(\.name), ["Actual", "Last"])
        XCTAssertTrue(MemberImports.aliases(in: text, from: root, nodeLimit: 1000).isEmpty)
        // Each declaration is seven nodes, so this file is over the default limit, as are the files it skips.
        let large = declarations(AnalysisLimits.default.maximumSyntaxNodesPerFile / 5)
        XCTAssertTrue(MemberImports.aliases(in: large).isEmpty)
    }

    private func replay(_ source: String, visitLimit: Int) throws
        -> (continues: Bool, exhausted: Bool, writes: Set<String>)
    {
        let fixture = SourceSnapshot(path: "replay.js", revision: .init("test"), language: .javascript, text: source)
        let parsed = try SourceAnalyzer().parse(fixture, limits: .default)
        let entity = try XCTUnwrap(parsed.entities.first { $0.name == "run" })
        let body = entity.body
        let simple = Dictionary(uniqueKeysWithValues: ["Slow", "Fast"].map { ($0, 0) })
        var flow = ScriptReceiverFlow(
            entity: entity,
            language: .javascript,
            annotations: [],
            simpleConstructors: simple
        )
        flow.collect(in: body)
        var replay = ScriptInvocationEffects(flow: flow, node: body, visitLimit: visitLimit, atEntry: true)
        var state = ScriptInvocationEffects.State(values: [:])
        let checkpoint = replay.stopCheckpoint()
        let continues = replay.visit(body, state: &state, context: .init(active: [], mode: .completion, isAsync: true))
        let paths = replay.takeStops(from: checkpoint)
        let writes = paths
            .reduce(into: PR60Script.types(in: state.writes)) { $0.formUnion(PR60Script.types(in: $1.state.writes)) }
        return (continues, replay.exhausted, writes)
    }

    private func moduleReceiver(_ name: String, after code: String) throws -> MemberReceiverBindings
        .PythonImportBinding?
    {
        let source = SourceSnapshot(
            path: "use.py",
            revision: .init("test"),
            language: .python,
            text: "from implementations import A as Alias, B, A as Other\n" + code + "\n"
        )
        let facts = try XCTUnwrap(PythonPackageBindings(snapshot: source))
        return facts.receiverNamespace.binding(name, at: Int.max)?.pythonImport
    }

    private static let classes = """
    class A:
        def hit(self): return "A"
    class B:
        def hit(self): return "B"

    """

    private static func aliasFile(literals: Int) -> String {
        "typealias Actual = Swift.Int\n" + String(repeating: "\"a\" ", count: literals) + "\n"
    }
}
