@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class PR65IteratorCleanupTests: XCTestCase {
    // MARK: B1 (R3-1)

    func testSyncGeneratorReenteringItselfFromItsFinalizerThrows() throws {
        for (reentry, control) in [
            ("it.return();", "it.return();"),
            ("it.next();", "it.return();"),
            ("it.return();", "it.throw(0);"),
            ("it.next();", "it.throw(0);")
        ] {
            let result = try syncReplay("""
            function run() {
                let item = new Slow();
                function* gen() { try { yield 0; } finally { \(reentry) } }
                const it = gen();
                it.next();
                try { \(control) item = new Continued(); } catch { item = new Caught(); }
            }
            """)
            XCTAssertFalse(result.exhausted, "\(reentry) \(control)")
            XCTAssertTrue(result.continues, "\(reentry) \(control)")
            XCTAssertTrue(result.writes.contains("Caught"), "\(reentry) \(control)")
        }
    }

    func testReenteringFinalizerTerminatesWithTheFullBudget() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", PR60Script.prelude + "\n" + """
            function reentry() {
                let item = new Slow();
                function* gen() { try { yield 0; } finally { it.return(); } }
                const it = gen();
                it.next();
                try { it.return(); } catch { item = new Fast(); }
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(try pr53Edges(report, callers: ["reentry"], members: ["charge"]), ["reentry -> ?charge"])
    }

    func testSyncGeneratorFinalizerWithoutReentryStillCompletes() throws {
        let result = try syncReplay("""
        function run() {
            let item = new Slow();
            function* gen() { try { yield 0; } finally { item = new Finalized(); } }
            const it = gen();
            it.next();
            try { it.return(); item = new Continued(); } catch { item = new Caught(); }
        }
        """)
        XCTAssertFalse(result.exhausted)
        XCTAssertTrue(result.writes.contains("Continued"))
        XCTAssertFalse(result.writes.contains("Caught"))
    }

    // MARK: Helpers

    private func syncReplay(_ source: String) throws
        -> (continues: Bool, exhausted: Bool, writes: Set<String>, exits: [ScriptInvocationEffects.Exit])
    {
        try replay(source, isAsync: false)
    }

    /// A small budget turns unbounded replay into visible exhaustion instead of a stack overflow.
    private func replay(_ source: String, isAsync: Bool = true, visitLimit: Int = 2000) throws
        -> (continues: Bool, exhausted: Bool, writes: Set<String>, exits: [ScriptInvocationEffects.Exit])
    {
        let fixture = SourceSnapshot(path: "replay.js", revision: .init("test"), language: .javascript, text: source)
        let parsed = try SourceAnalyzer().parse(fixture, limits: .default)
        let entity = try XCTUnwrap(parsed.entities.first { $0.name == "run" })
        let body = entity.body
        let constructors = ["Slow", "Fast", "Continued", "Unexpected", "Caught", "Reached", "Finalized", "Later"]
        let simple = Dictionary(uniqueKeysWithValues: constructors.map { ($0, 0) })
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
        let continues = replay.visit(
            body,
            state: &state,
            context: .init(active: [], mode: .completion, isAsync: isAsync)
        )
        let paths = replay.takeStops(from: checkpoint)
        let writes = paths
            .reduce(into: PR60Script.types(in: state.writes)) { $0.formUnion(PR60Script.types(in: $1.state.writes)) }
        return (continues, replay.exhausted, writes, paths.map(\.exit))
    }
}
