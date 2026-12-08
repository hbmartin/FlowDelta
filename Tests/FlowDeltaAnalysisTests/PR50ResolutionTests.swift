@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

final class PR50ResolutionTests: XCTestCase {
    func testPromiseAndFinalizerResumeAtEachAwait() throws {
        try assertCharges("""
        async function pendingReplacement() {
            let item = new Slow(), gate = true;
            async function change() { await 0; await 0; gate ||= (item = new Fast()); }
            async function replacement() { await 0; gate = false; await 0; }
            async function wrap() {
                try { return change(); } finally { return replacement(); }
            }
            await wrap();
            return item.charge();
        }
        async function betweenAwaits() {
            let item = new Slow(), gate = false;
            async function change() { await 0; gate = true; await 0; gate ||= (item = new Fast()); }
            async function wrap() {
                try { return change(); } finally { await 0; gate = false; }
            }
            await wrap();
            return item.charge();
        }
        async function afterCaller() {
            let item = new Slow();
            async function change() { await 0; await 0; item = new Fast(); }
            async function wrap() {
                try { return change(); } finally { return 0; }
            }
            await wrap();
            return item.charge();
        }
        async function fulfilledReplacement() {
            let item = new Slow(), gate = true;
            async function change() { await 0; await 0; gate ||= (item = new Fast()); }
            async function replacement() { gate = false; }
            async function wrap() {
                try { return change(); } finally { return replacement(); }
            }
            await wrap();
            return item.charge();
        }
        """, expected: [
            "pendingReplacement": "Fast", "betweenAwaits": "Fast", "afterCaller": "Slow", "fulfilledReplacement": "Fast"
        ])
    }

    func testOpaqueAwaitRetainsCallbacksFromTheSuspendedScope() throws {
        try assertCharges("""
        async function unresolved(pending) {
            let item = new Slow();
            async function original() {
                const update = () => { item = new Fast(); };
                await pending;
                update();
            }
            async function wrap() {
                try { return original(); } finally { await 0; }
            }
            async function observe() { try { await wrap(); } catch {} }
            await observe();
            return item.charge();
        }
        """, expected: ["unresolved": nil])
    }

    func testOnlyTheAdoptedPromiseCanRejectTheAwait() throws {
        try assertCharges("""
        async function discardedRejection() {
            let item = new Slow();
            async function original() { await 0; throw 1; }
            async function replacement() { await 0; await 0; }
            async function wrap() {
                try { return original(); } finally { return replacement(); }
            }
            async function observe() {
                try { await wrap(); } catch { item = new Fast(); }
            }
            await observe();
            return item.charge();
        }
        async function replacementRejection() {
            let item = new Slow();
            async function original() { await 0; await 0; }
            async function replacement() { await 0; throw 1; }
            async function wrap() {
                try { return original(); } finally { return replacement(); }
            }
            async function observe() {
                try { await wrap(); } catch { item = new Fast(); }
            }
            await observe();
            return item.charge();
        }
        """, expected: ["discardedRejection": "Slow", "replacementRejection": "Fast"])
    }

    func testFailedDestructuringRetainsOnlyCompletedWrites() throws {
        try assertCharges("""
        async function partialArray() {
            let gate = true, item = new Slow();
            async function wrap() {
                const locked = 1;
                try { [gate, locked, gate] = [false, 0, true]; }
                catch { gate ||= (item = new Fast()); }
            }
            await wrap();
            return item.charge();
        }
        async function partialObject() {
            let gate = true, item = new Slow();
            async function wrap() {
                const locked = 1;
                try { ({ a: gate, b: locked, c: gate } = { a: false, b: 0, c: true }); }
                catch { gate ||= (item = new Fast()); }
            }
            await wrap();
            return item.charge();
        }
        async function snapshots() {
            let gate = true, item = new Slow();
            async function wrap() {
                const locked = 1;
                try { [gate, locked] = [gate, gate = false]; }
                catch { gate ||= (item = new Fast()); }
            }
            await wrap();
            return item.charge();
        }
        async function simpleConst() {
            let gate = true, item = new Slow();
            async function wrap() {
                const locked = 1;
                try { locked = false; } catch { gate ||= (item = new Fast()); }
            }
            await wrap();
            return item.charge();
        }
        """, expected: ["partialArray": "Fast", "partialObject": "Fast", "snapshots": "Slow", "simpleConst": "Slow"])
    }

    func testLexicalReadsThrowAtTheirEvaluationPoint() throws {
        try assertCharges("""
        async function lexicalRead() {
            let gate = false, item = new Slow();
            async function wrap() {
                try { ({x: 0}).x; gate = true; late; } catch { gate &&= (item = new Fast()); }
                let late;
            }
            await wrap();
            return item.charge();
        }
        async function initializedRead() {
            let gate = false, item = new Slow();
            async function wrap() {
                let late;
                try { ({x: 0}).x; gate = true; late; } catch { gate &&= (item = new Fast()); }
            }
            await wrap();
            return item.charge();
        }
        """, expected: ["lexicalRead": "Fast", "initializedRead": "Slow"])
    }

    func testVoidIsNonThenableButItsOperandStillRuns() throws {
        try assertCharges("""
        async function returnedVoid() {
            let item = new Slow();
            async function wrap() { return void 0; }
            async function observe() {
                try { await wrap(); } catch { item = new Fast(); }
            }
            await observe();
            return item.charge();
        }
        async function awaitedVoid() {
            let item = new Slow();
            async function wrap() {
                try { await void 0; } catch { item = new Fast(); }
            }
            await wrap();
            return item.charge();
        }
        async function throwingOperand() {
            let item = new Slow();
            function fail() { throw 1; }
            async function wrap() { return void fail(); }
            async function observe() {
                try { await wrap(); } catch { item = new Fast(); }
            }
            await observe();
            return item.charge();
        }
        """, expected: ["returnedVoid": "Slow", "awaitedVoid": "Slow", "throwingOperand": "Fast"])
    }

    func testThrowSummaryRetainsWritesWithoutOneStatePerRead() throws {
        let count = 256
        let declarations = (0 ..< count).map { "let v\($0) = false;" }.joined(separator: "\n")
        let reads = (0 ..< count).map { "v\($0) = true; input.value;" }.joined(separator: "\n")
        let source = SourceSnapshot(path: "summary.js", revision: .init("r"), language: .javascript, text: """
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
        var flow = ScriptReceiverFlow(entity: entity, language: .javascript, annotations: [])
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

    func testPythonClassSuiteReadsUseTheImportAtExecutionTime() throws {
        let report = try analyzeMembers([
            ("alpha.py", .python, "", pythonClass("A")),
            ("beta.py", .python, "", pythonClass("B")),
            ("eager.py", .python, "", """
            from alpha import A as mod
            class Direct:
                result = mod.Client().save()
            class Temporary:
                captured = mod.Client()
                result = captured.save()
                def deferred_field(self): return self.captured.save()
            from beta import B as mod
            def deferred_direct(): return mod.Client().save()
            def deferred_temporary():
                captured = mod.Client()
                return captured.save()
            """)
        ])
        let saved = try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: JSONEncoder().encode(report))
        for version in [report, saved] {
            let entities = Dictionary(uniqueKeysWithValues: version.entityChanges.compactMap(\.new).map { ($0.id, $0) })
            let links = (version.concerns ?? []).flatMap(\.links).filter {
                $0.isMemberReference == true && entities[$0.to]?.name == "save"
            }
            for name in ["Direct", "Temporary"] {
                let paths = links.filter { entities[$0.from]?.name == name }.compactMap { entities[$0.to]?.path }
                XCTAssertEqual(paths, ["alpha.py"], name)
            }
            XCTAssertEqual(savePaths(version, from: "Temporary.deferred_field", parameters: "self"), ["alpha.py"])
            for name in ["deferred_direct", "deferred_temporary"] {
                XCTAssertEqual(savePaths(version, from: name), ["beta.py"], name)
            }
        }
    }

    func testPythonClassSuiteNamespaceIsRevisionSpecific() throws {
        let report = try analyzeMembers([
            ("alpha.py", .python, pythonClass("A"), pythonClass("A")),
            ("beta.py", .python, pythonClass("B"), pythonClass("B")),
            ("eager.py", .python, """
            from alpha import A as mod
            class Holder:
                captured = mod.Client()
                result = captured.save()
            from beta import B as mod
            """, """
            from beta import B as mod
            class Holder:
                captured = mod.Client()
                result = captured.save()
            from alpha import A as mod
            """)
        ])
        let index = MemberIndex(files: report.files)
        let change = try XCTUnwrap(report.entityChanges.first { ($0.new ?? $0.old)?.name == "Holder" })
        for (entity, side, expected) in [
            (change.old, MemberIndex.Side.base, "alpha.py"),
            (change.new, .target, "beta.py")
        ] {
            let entity = try XCTUnwrap(entity)
            let receiver = try XCTUnwrap(index.reads(of: entity, side: side)?.receivers["save"]?.first)
            guard case let .pythonImportedType(imported) = receiver
            else { return XCTFail("Expected an imported receiver") }
            let scope = index.scope(of: entity, family: .python, side: side)
            XCTAssertEqual(index.pythonImportedScope(imported, from: scope)?.path, expected)
        }
    }

    func testPythonOrdinaryClassRebindingAndMatchCapturesInvalidateOrigins() throws {
        let report = try analyzeMembers([
            ("lib.py", .python, "", """
            \(pythonClass("Outer"))
            \(pythonClass("Replacement"))
            \(pythonClass("Unchanged"))
            Outer = Replacement
            """),
            ("alpha.py", .python, "", pythonClass("A")),
            ("beta.py", .python, "", pythonClass("B")),
            ("read.py", .python, "", """
            from lib import Outer, Unchanged
            def rebound(): return Outer.Client().save()
            def unchanged(): return Unchanged.Client().save()
            """),
            ("capture.py", .python, "", """
            from alpha import A as mod
            from beta import B as replacement
            match replacement:
                case mod: pass
            def captured(): return mod.Client().save()
            """),
            ("compound.py", .python, "", """
            from alpha import A as mod
            from beta import B as replacement
            match [replacement]:
                case [_ as mod]: pass
            def compound(): return mod.Client().save()
            """),
            ("value.py", .python, "", """
            from alpha import A as mod
            import beta
            match beta.B:
                case beta.B: pass
                case _: pass
            def retained(): return mod.Client().save()
            """)
        ])
        for name in ["rebound", "captured", "compound"] {
            XCTAssertEqual(savePaths(report, from: name), ["<external>"], name)
        }
        XCTAssertEqual(savePaths(report, from: "unchanged"), ["lib.py"])
        XCTAssertEqual(savePaths(report, from: "retained"), ["alpha.py"])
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

    private func savePaths(
        _ report: RevisionFlowDeltaReport,
        from caller: String,
        parameters: String = ""
    ) -> [String] {
        guard let graph = report.callGraph else { return [] }
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        return graph.edges.compactMap { edge in
            guard nodes[edge.caller]?.name == caller + "(" + parameters + ")",
                  let target = nodes[edge.callee], target.name.contains("save") else { return nil }
            return target.path ?? "<external>"
        }
    }
}
