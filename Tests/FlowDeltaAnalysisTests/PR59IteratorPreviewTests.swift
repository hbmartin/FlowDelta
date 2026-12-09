@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import FlowDeltaParse
import XCTest

final class PR59IteratorPreviewTests: XCTestCase {
    func testQueuePreviewChecksDeltasAndJoinsOnlyRequestedOverlayValues() throws {
        var previous: ScriptIteratorPreviews.Statistics?
        for count in [16, 32, 64] {
            let bindings = (0 ..< count).map { "const cb\($0) = noop; let written\($0) = 0;" }.joined(separator: "\n")
            let segments = (0 ..< count).map { index in
                let prior = index > 0 ? "written\(index - 1)();" : ""
                return "cb\(index)(); \(prior) written\(index) = cb\(index); yield 0;"
            }.joined(separator: "\n")
            let queued = String(repeating: "void it.next();\n", count: count + 2)
            let source = SourceSnapshot(path: "use.js", revision: .init("r"), language: .javascript, text: """
            async function run() {
                function noop() {}
                \(bindings)
                async function* gen() { yield 0; \(segments) }
                const it = gen();
                \(queued)
            }
            """)
            let parsed = try SourceAnalyzer().parse(source, limits: .default)
            let entity = try XCTUnwrap(parsed.entities.first { $0.name == "run" })
            var flow = ScriptReceiverFlow(entity: entity, language: .javascript, annotations: [])
            flow.collect(in: entity.body)

            let statistics = flow.iteratorPreviews.statistics
            XCTAssertGreaterThanOrEqual(statistics.dependencyChecks, count - 1)
            XCTAssertEqual(statistics.overlayJoins, count - 1)
            if let previous {
                XCTAssertLessThanOrEqual(statistics.dependencyChecks, 2 * previous.dependencyChecks + 4)
                XCTAssertLessThanOrEqual(statistics.overlayJoins, 2 * previous.overlayJoins + 1)
            }
            previous = statistics
        }
    }

    func testPreviewRevalidatesReplayCapturesAfterRebinding() throws {
        let report = try analyzeMembers([
            ("use.js", .javascript, "", """
            class Slow { charge() {} }
            class Fast { charge() {} }
            async function run() {
                let item = new Slow();
                await (async () => {
                    let effect = () => {};
                    async function* gen() { yield 0; effect(); yield 1; yield 2; }
                    const it = gen();
                    void it.next();
                    void it.next();
                    effect = () => { item = new Fast(); };
                    void it.next();
                    await 0;
                })();
                return item.charge();
            }
            """)
        ])
        XCTAssertEqual(try pr53Edges(report, callers: ["run"], members: ["charge"]), ["run -> ?charge"])
    }

    func testPreviewCursorRejectsDivergentJournalsAndExpiredCaptures() {
        let store = ScriptIteratorPreviews()
        var pending = ScriptIteratorFact.Pending(
            frame: .init(statement: 0, scope: 0 ..< 100, state: .init(values: [:])),
            site: nil
        )
        let watched = ScriptReceiverFlow.Location(name: "watched", scope: 0 ..< 100)
        let other = ScriptReceiverFlow.Location(name: "other", scope: 0 ..< 100)
        let seed = store.replayChanged(other, after: 0)
        let initial = store.start(
            pending,
            scheduled: true,
            at: 20,
            through: 22,
            sourceRevision: 0,
            replayRevision: seed
        )
        initial.preview.replayReads.insert(watched)
        initial.preview.sourceReads.insert(watched)
        initial.preview.window.end = 20 ..< 30
        pending.preview = initial.cursor
        func update(
            _ end: Int = 22, source: Int = 0, replay: Int?, scheduled: Bool = true
        ) -> Bool {
            store.start(
                pending,
                scheduled: scheduled,
                at: 20,
                through: end,
                sourceRevision: source,
                replayRevision: replay
            ).reused
        }
        XCTAssertFalse(update(30, replay: seed))
        XCTAssertFalse(update(source: store.sourceChanged(watched, after: 0), replay: seed))
        XCTAssertFalse(update(replay: store.replayChanged(watched, after: seed)))
        XCTAssertFalse(update(replay: store.replayChanged(other, after: 0)))
        XCTAssertFalse(update(replay: nil))
        XCTAssertFalse(update(replay: seed, scheduled: false))
        XCTAssertTrue(update(
            source: store.sourceChanged(other, after: 0),
            replay: store.replayChanged(other, after: seed)
        ))
        XCTAssertFalse(update(replay: seed))
    }

    func testCaptureWindowRespectsShadowingAndScopeExpiry() throws {
        let snapshot = SourceSnapshot(
            path: "use.js", revision: .init("r"), language: .javascript, text: "function run() {}"
        )
        let parsed = try SourceAnalyzer().parse(snapshot, limits: .default)
        let entity = try XCTUnwrap(parsed.entities.first { $0.name == "run" })
        var flow = ScriptReceiverFlow(entity: entity, language: .javascript, annotations: [])
        let scope = 10 ..< 100
        let watched = ScriptReceiverFlow.Location(name: "watched", scope: scope)
        flow.addBinding("watched", hint: .init(), evidence: .known, in: 20 ..< 90, scope: scope)
        flow.addBinding("watched", hint: .init(), evidence: .known, in: 40 ..< 60, scope: scope)

        XCTAssertEqual(flow.captureWindow(at: watched, from: 25, through: 30).end, 20 ..< 40)
        XCTAssertEqual(flow.captureWindow(at: watched, from: 25, through: 45).end, 40 ..< 60)
        XCTAssertEqual(flow.captureWindow(at: watched, from: 66, through: 70).end, 60 ..< 90)
        XCTAssertEqual(flow.captureWindow(at: watched, from: 66, through: 101).start, 60 ..< 90)
        XCTAssertEqual(flow.captureWindow(at: watched, from: 66, through: 101).end.lowerBound, 100)
        XCTAssertEqual(flow.captureWindow(at: watched, from: 5, through: 30).start.upperBound, 10)
        XCTAssertEqual(flow.captureWindow(at: watched, from: 20, through: 10).end, 10 ..< 20)
    }
}
