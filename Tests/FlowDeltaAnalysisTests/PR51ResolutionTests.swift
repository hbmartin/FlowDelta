@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class PR51ResolutionTests: XCTestCase {
    func testSynchronousFinalizerThrowReachesTheEnclosingHandler() throws {
        try assertCharges("""
        async function innerCatch() {
            let item = new Slow();
            async function original() { await 0; }
            async function wrap() {
                try { try { return original(); } finally { throw 0; } }
                catch { item = new Fast(); }
            }
            await wrap();
            return item.charge();
        }
        async function handledLocally() {
            let item = new Slow();
            async function original() { await 0; }
            async function wrap() {
                try { try { return original(); } finally { throw 0; } } catch {}
            }
            async function observe() { try { await wrap(); } catch { item = new Fast(); } }
            await observe();
            return item.charge();
        }
        async function uncaught() {
            let item = new Slow();
            async function original() { await 0; }
            async function wrap() { try { return original(); } finally { throw 0; } }
            async function observe() { try { await wrap(); } catch { item = new Fast(); } }
            await observe();
            return item.charge();
        }
        """, expected: ["innerCatch": "Fast", "handledLocally": "Slow", "uncaught": "Fast"])
    }

    func testOpaqueDiscardedPromiseKeepsTheSelectedOutcome() throws {
        try assertCharges("""
        async function opaqueFulfilled(pending) {
            let item = new Slow();
            async function original() { await pending; }
            async function replacement() {}
            async function wrap() { try { return original(); } finally { return replacement(); } }
            async function observe() { try { await wrap(); } catch { item = new Fast(); } }
            await observe();
            return item.charge();
        }
        async function opaqueRejected(pending) {
            let item = new Slow();
            async function original() { await pending; }
            async function replacement() { throw 0; }
            async function wrap() { try { return original(); } finally { return replacement(); } }
            async function observe() { try { await wrap(); } catch { item = new Fast(); } }
            await observe();
            return item.charge();
        }
        """, expected: ["opaqueFulfilled": "Slow", "opaqueRejected": "Fast"])
    }

    func testDiscardedContinuationKeepsItsCallbackParameter() throws {
        try assertCharges("""
        async function releasedScope() {
            let item = new Slow();
            async function original(update) { await 0; update(); }
            async function intermediate(update) { return original(update); }
            function wrap() {
                try { return intermediate(() => { item = new Fast(); }); } finally { return 0; }
            }
            await wrap();
            return item.charge();
        }
        """, expected: ["releasedScope": nil])
    }

    func testLaterThrowRetainsPossibleInitializationOfCapturedBinding() throws {
        try assertCharges("""
        async function lateCatch(input) {
            let item = new Slow();
            async function change() {
                let cb;
                try {
                    cb = () => { late; item = new Fast(); };
                    input.value;
                    let late;
                    input.value;
                } catch { cb(); }
            }
            try { await change(); } catch {}
            return item.charge();
        }
        async function beforeInitialization(input) {
            let item = new Slow();
            async function change() {
                let cb;
                try {
                    cb = () => { late; item = new Fast(); };
                    input.value;
                    let late;
                } catch { cb(); }
            }
            try { await change(); } catch {}
            return item.charge();
        }
        """, expected: ["lateCatch": nil, "beforeInitialization": "Slow"])
    }

    func testDestructuringReplaysSequenceOperandsInOrderOnce() throws {
        try assertCharges("""
        async function sequenceArray() {
            let item = new Slow();
            function change() { let x; [x] = (item = new Fast(), [0]); }
            await change();
            return item.charge();
        }
        async function sequenceObject() {
            let item = new Slow(), gate = true;
            function change() {
                let x;
                ({x} = (gate = false, gate ||= (item = new Fast()), {x: 0}));
            }
            await change();
            return item.charge();
        }
        async function sequenceAbrupt() {
            let item = new Slow();
            function abrupt() { throw 0; }
            function change() { let x; [x] = (abrupt(), [item = new Fast()]); }
            try { await change(); } catch {}
            return item.charge();
        }
        async function singleEvaluation() {
            let item = new Slow(), gate = false;
            function once() { gate &&= (item = new Fast()); gate = true; }
            function change() { let x; [x] = (0, [once()]); }
            await change();
            return item.charge();
        }
        """, expected: [
            "sequenceArray": "Fast", "sequenceObject": "Fast", "sequenceAbrupt": "Slow", "singleEvaluation": "Slow"
        ])
    }

    func testDeclarationDefaultsUseTheProjectedValueAndEarlierBindings() throws {
        try assertCharges("""
        async function declarationDefined() {
            let item = new Slow();
            async function change() {
                let [x = late, y = late, z = late] = [0, new Slow(), () => {}];
                let late;
                item = new Fast();
            }
            async function observe() { try { await change(); } catch {} }
            await observe();
            return item.charge();
        }
        async function declarationUndefined() {
            let item = new Slow();
            async function change() { let [x = late] = [void 0]; let late; item = new Fast(); }
            async function observe() { try { await change(); } catch {} }
            await observe();
            return item.charge();
        }
        async function declarationNull() {
            let item = new Slow();
            async function change() { let [x = late] = [null]; let late; item = new Fast(); }
            async function observe() { try { await change(); } catch {} }
            await observe();
            return item.charge();
        }
        async function earlierBinding() {
            let item = new Slow();
            async function change() {
                const [first = () => { item = new Fast(); }, second = first] = [void 0, void 0];
                second();
            }
            await change();
            return item.charge();
        }
        async function prefixInitialization() {
            let item = new Slow();
            async function change() {
                let cb;
                try {
                    cb = () => first();
                    let [first = () => { item = new Fast(); }, second = late] = [void 0, void 0];
                    let late;
                } catch { cb(); }
            }
            await change();
            return item.charge();
        }
        """, expected: [
            "declarationDefined": "Fast", "declarationUndefined": "Slow", "declarationNull": "Fast",
            "earlierBinding": "Fast", "prefixInitialization": "Fast"
        ])
    }

    func testNullishSourcesThrowBeforeAnyTargetEffects() throws {
        try assertCharges("""
        async function nullObject() {
            let item = new Slow();
            async function change() { let x; try { ({[(item = new Fast())]: x} = null); } catch {} }
            await change();
            return item.charge();
        }
        async function nullArray() {
            let item = new Slow();
            async function change() { let x; try { [x = (item = new Fast())] = null; } catch {} }
            await change();
            return item.charge();
        }
        async function emptyObject() {
            let item = new Slow();
            async function change() { try { let {} = undefined; item = new Fast(); } catch {} }
            await change();
            return item.charge();
        }
        async function nestedSource() {
            let item = new Slow(), gate = true;
            async function change() {
                try { let [{[(gate = true)]: x}] = [void (gate = false)]; }
                catch { gate ||= (item = new Fast()); }
            }
            await change();
            return item.charge();
        }
        async function validComputedKey() {
            let item = new Slow();
            async function change() { let {[(item = new Fast(), "x")]: x} = {x: 1}; }
            await change();
            return item.charge();
        }
        """, expected: [
            "nullObject": "Slow", "nullArray": "Slow", "emptyObject": "Slow",
            "nestedSource": "Fast", "validComputedKey": "Fast"
        ])
    }

    func testImmediateConstructorsKeepASingleThrowSummary() throws {
        let count = 256
        let declarations = (0 ..< count).map { "let v\($0) = false;" }.joined(separator: "\n")
        let reads = (0 ..< count).map { "v\($0) = true; input.value; new Fast();" }.joined(separator: "\n")
        let source = SourceSnapshot(path: "summary.js", revision: .init("r"), language: .javascript, text: """
        class Fast {}
        function run(input) {
            \(declarations)
            function helper() { \(reads) }
            helper();
        }
        """)
        let analysis = try SourceAnalyzer().parse(source, limits: .default)
        let entity = try XCTUnwrap(analysis.entities.first { $0.name == "run" })
        let helper = try XCTUnwrap(entity.body.children.first { $0.kind == "function_declaration" })
        let body = try XCTUnwrap(helper.firstChild(fieldName: "body"))
        let call = try XCTUnwrap(entity.body.children.last { $0.kind == "expression_statement" }?
            .children.first { $0.kind == "call_expression" })
        var flow = ScriptReceiverFlow(
            entity: entity, language: .javascript, annotations: [], simpleConstructors: ["Fast": 0]
        )
        flow.collect(in: entity.body)
        var replay = ScriptInvocationEffects(flow: flow, node: call)
        var state = ScriptInvocationEffects.State(values: [:])
        XCTAssertTrue(replay.visit(body, state: &state, context: .init(active: [helper.id], mode: .completion)))
        let exits = replay.takeStops(from: 0)
        XCTAssertEqual(exits.map(\.exit), [.thrown])
        let thrown = try XCTUnwrap(exits.first?.state)
        XCTAssertEqual(thrown.writes.count, count)
        XCTAssertEqual(thrown.values.first { $0.key.name == "v0" }?.value.truth, .truthy)
        XCTAssertEqual(thrown.values.first { $0.key.name == "v255" }?.value.truth, .unknown)
    }

    func testPythonClassReplacingImportUsesSameFileDeclarationInOrder() throws {
        for path in ["use.py", "pkg/__init__.py"] {
            let report = try analyzeMembers([
                ("lib.py", .python, "", pythonClass("A")),
                ("other.py", .python, "", pythonClass("Outer")),
                (path, .python, "", """
                from lib import A as Outer

                class Early:
                    client = Outer.Client()
                    def save_client(self): return self.client.save()

                \(pythonClass("Outer"))

                class Late:
                    client = Outer.Client()
                    def save_client(self): return self.client.save()

                def through_local():
                    item = Outer.Client()
                    return item.save()

                def direct(): return Outer.Client().save()
                def qualified(): return Outer.Client.save(None)
                def shadowed(Outer): return Outer.Client().save()
                """)
            ])
            XCTAssertEqual(try saveDestinations(report, from: "Early.save_client(self)"), ["lib.py"])
            XCTAssertEqual(try saveDestinations(report, from: "Late.save_client(self)"), [path])
            XCTAssertEqual(try saveDestinations(report, from: "through_local()"), [path])
            XCTAssertEqual(try saveDestinations(report, from: "direct()"), [path])
            XCTAssertEqual(try saveDestinations(report, from: "qualified()"), [path])
            XCTAssertEqual(try saveDestinations(report, from: "shadowed(Outer)"), ["<external>"])
        }
    }

    func testPythonClassReplacementCanStillBeInvalidated() throws {
        let prefix = """
        from lib import A as Outer
        \(pythonClass("Outer"))
        """
        let report = try analyzeMembers([
            ("lib.py", .python, "", pythonClass("A")),
            ("assigned.py", .python, "", """
            \(prefix)
            Outer = replacement
            def assigned(): return Outer.Client().save()
            """),
            ("captured.py", .python, "", """
            \(prefix)
            match replacement:
                case Outer: pass
            def captured(): return Outer.Client().save()
            """),
            ("conditional.py", .python, "", """
            from lib import A as Outer
            if condition:
                class Outer:
                    class Client:
                        def save(self): pass
            def maybe_replaced(): return Outer.Client().save()
            """)
        ])
        for function in ["assigned()", "captured()", "maybe_replaced()"] {
            XCTAssertEqual(try saveDestinations(report, from: function), ["<external>"])
        }
    }

    private func assertCharges(
        _ source: String, expected: [String: String?], file: StaticString = #filePath, line: UInt = #line
    ) throws {
        for (language, path) in [(SourceLanguage.javascript, "run.js"), (.typescript, "run.ts")] {
            let report = try analyzeMembers([(path, language, "", """
            class Slow { charge() {} }
            class Fast { charge() {} }
            \(source)
            """)])
            for (caller, type) in expected {
                let edge = type.map { "\(caller) -> \($0).charge receiver added" } ?? "\(caller) -> ?charge - added"
                XCTAssertEqual(
                    callEdges(in: report, from: [caller]).filter { $0.contains("charge") },
                    [edge],
                    path,
                    file: file,
                    line: line
                )
            }
        }
    }

    private func pythonClass(_ name: String) -> String {
        """
        class \(name):
            class Client:
                def save(self): pass
        """
    }

    private func saveDestinations(_ report: RevisionFlowDeltaReport, from caller: String) throws -> [String] {
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        return graph.edges.compactMap { edge in
            guard nodes[edge.caller]?.name == caller, let target = nodes[edge.callee],
                  target.name == "save" || target.name.hasSuffix(".save(self)") else { return nil }
            return target.path ?? "<external>"
        }
    }
}
