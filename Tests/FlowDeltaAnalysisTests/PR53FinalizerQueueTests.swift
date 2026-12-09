@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class PR53FinalizerQueueTests: XCTestCase {
    private typealias Effects = ScriptInvocationEffects

    func testSuspendedFinalizersResumeTheOuterFrameInOrder() throws {
        let (flow, run, call, initial) = try replayFixture()
        let (original, body, first) = try parts(of: "original", in: run)
        let (_, firstFinalizer, firstFinalizerAwait) = try parts(of: "inner", in: run)
        let (_, outer, _) = try parts(of: "outer", in: run)
        let scope = Effects.DeferredScope(
            range: body.range.utf16Range,
            values: [:],
            initialized: [],
            maybeInitialized: []
        )
        let originalResume = Effects.Settlement.continuation(
            .init(offset: first.range.start.utf16Offset, mayReject: false), callable: original.id, active: [original.id]
        )
        let frame = Effects.FinalizerFrame(
            body: firstFinalizer,
            site: .init(offset: firstFinalizerAwait.range.start.utf16Offset, mayReject: false),
            active: [],
            enclosing: [outer]
        )
        var replay = Effects(flow: flow, node: call)
        let paths = replay.settleFinalization(
            .scoped(scope, originalResume), finalizer: .resuming(frame), from: initial
        )
        XCTAssertEqual(paths.map(\.exit), [.normal])
        let state = try XCTUnwrap(paths.first?.state)
        XCTAssertEqual(state.values.first { $0.key.name == "flag" }?.value.truth, .falsy)
        XCTAssertEqual(state.writes.filter { $0.location.name == "flag" }.count, 2)
    }

    func testReplacingFinalizerChoosesItsPromiseOverTheOriginalRejection() throws {
        let (flow, run, call, initial) = try replayFixture()
        let (_, finalizerBody, awaitNode) = try parts(of: "replace", in: run)
        let frame = Effects.FinalizerFrame(
            body: finalizerBody, site: .init(offset: awaitNode.range.start.utf16Offset, mayReject: false), active: []
        )
        var replay = Effects(flow: flow, node: call)
        let paths = replay.settleFinalization(.rejected, finalizer: .resuming(frame), from: initial)
        XCTAssertEqual(paths.map(\.exit), [.normal])
        XCTAssertEqual(paths.first?.state.values.first { $0.key.name == "flag" }?.value.truth, .truthy)
    }

    func testOpaqueOriginalPromiseKeepsTheSelectedReplacementOutcome() throws {
        let (flow, _, call, initial) = try replayFixture()
        var replay = Effects(flow: flow, node: call)
        let paths = replay.settleFinalization(
            .unknown, finalizer: .returning(.fulfilled, adopting: true), from: initial
        )
        XCTAssertEqual(paths.map(\.exit), [.normal])
        let rejected = replay.settleFinalization(
            .unknown, finalizer: .returning(.rejected, adopting: false), from: initial
        )
        XCTAssertEqual(rejected.map(\.exit), [.thrown])
    }

    func testWideningReplacementAndResumingFinalizersKeepsOnlyCapturedWrites() throws {
        let (flow, run, call, initial) = try replayFixture()
        let (result, body, awaitNode) = try parts(of: "result", in: run)
        let local = ScriptReceiverFlow.Location(name: "local", scope: body.range.utf16Range)
        let scope = Effects.DeferredScope(
            range: body.range.utf16Range,
            values: [local: ScriptCallbackValue(truth: .falsy)],
            initialized: [local],
            maybeInitialized: [local]
        )
        let continuation = Effects.Settlement.continuation(
            .init(offset: awaitNode.range.start.utf16Offset, mayReject: false), callable: result.id, active: [result.id]
        )
        let (_, outer, outerAwait) = try parts(of: "outer", in: run)
        let frame = Effects.FinalizerFrame(
            body: outer, site: .init(offset: outerAwait.range.start.utf16Offset, mayReject: false), active: []
        )
        let pending: [Effects.Settlement] = [
            .finalizing(.fulfilled, .returning(.scoped(scope, continuation), adopting: true)),
            .finalizing(.scoped(scope, continuation), .resuming(frame))
        ]

        var replay = Effects(flow: flow, node: call)
        var state = initial
        let writes = replay.widenContinuations(pending, state: &state)

        XCTAssertEqual(Set(writes.map(\.location.name)), ["flag"])
        XCTAssertEqual(state.values.first { $0.key.name == "flag" }?.value.truth, .unknown)
        XCTAssertNil(state.values[local])
    }

    private func replayFixture() throws -> (ScriptReceiverFlow, SourceEntity, SyntaxNode, Effects.State) {
        let snapshot = SourceSnapshot(path: "queue.js", revision: .init("target"), language: .javascript, text: """
        function run() {
            let flag = false;
            async function original() { await 0; await 0; flag = true; }
            async function inner() { await 0; await 0; }
            async function outer() { await 0; flag = false; }
            async function result() { let local = false; await 0; local = true; flag = true; }
            async function replace() { await 0; return result(); }
            replace();
        }
        """)
        let analysis = try SourceAnalyzer().parse(snapshot, limits: .default)
        let run = try XCTUnwrap(analysis.entities.first { $0.name == "run" })
        var flow = ScriptReceiverFlow(entity: run, language: .javascript, annotations: [])
        flow.collect(in: run.body)
        let call = try XCTUnwrap(run.body.children.last { $0.kind == "expression_statement" }?
            .children.first { $0.kind == "call_expression" })
        let offset = call.range.start.utf16Offset
        let scope = try XCTUnwrap(flow.binding("flag", at: offset)?.scriptScope)
        let location = ScriptReceiverFlow.Location(name: "flag", scope: scope)
        let state = Effects.State(
            values: [location: ScriptCallbackValue(truth: .falsy)],
            initialized: [location],
            maybeInitialized: [location]
        )
        return (flow, run, call, state)
    }

    private func parts(of name: String, in owner: SourceEntity) throws -> (SyntaxNode, SyntaxNode, SyntaxNode) {
        let function = try XCTUnwrap(owner.body.children.first { $0.firstChild(fieldName: "name")?.text == name })
        let body = try XCTUnwrap(function.firstChild(fieldName: "body"))
        return try (function, body, XCTUnwrap(body.firstDescendant(kind: "await_expression")))
    }
}
