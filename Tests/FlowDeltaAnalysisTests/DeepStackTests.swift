@testable import FlowDeltaAnalysis
import Foundation
import XCTest

/// `DeepStack.run` and `DeepStackExecutor` run work on deep-stack threads, and never wait for a thread the system
/// refuses to start.
final class DeepStackTests: XCTestCase {
    private enum Failure: Error {
        case expected
    }

    func testRunReturnsFromADeepThreadThatRunsNestedCallsItself() throws {
        let caller = ObjectIdentifier(Thread.current)
        XCTAssertFalse(DeepStack.isCurrentThreadDeep)

        let threads = try DeepStack.run { () throws -> [ObjectIdentifier] in
            XCTAssertTrue(DeepStack.isCurrentThreadDeep)
            return try [ObjectIdentifier(Thread.current), DeepStack.run { ObjectIdentifier(Thread.current) }]
        }

        XCTAssertNotEqual(threads[0], caller)
        XCTAssertEqual(threads[1], threads[0])
        XCTAssertThrowsError(try DeepStack.run { () throws -> Int in throw Failure.expected }) { error in
            XCTAssertEqual(error as? Failure, .expected)
        }
    }

    func testRunRefusesToExecuteWhenNoThreadStarts() {
        let refuse: DeepStack.ThreadStarter = { _, _ in false }
        let executed = Flag()

        XCTAssertThrowsError(try DeepStack.run({ executed.set() }, startThread: refuse)) {
            XCTAssertTrue($0 is DeepStackUnavailableError)
        }
        XCTAssertFalse(executed.isSet)
    }

    func testCancellationTakesPrecedenceWhenTheWorkerCannotStart() async throws {
        let executed = Flag()
        let refuse: DeepStack.ThreadStarter = { _, _ in false }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try DeepStack.run({ executed.set() }, startThread: refuse)
        }
        do {
            try await task.value
            XCTFail("Expected the cancelled run to throw")
        } catch is CancellationError {}
        XCTAssertFalse(executed.isSet)
    }

    func testRunStartsCancelledWhenTheCallingTaskIsCancelled() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try DeepStack.run { Task.isCancelled }
        }

        let cancelled = try await task.value
        XCTAssertTrue(cancelled)
    }

    func testRunIsCancelledWhenTheCallingTaskIsCancelledLater() async throws {
        let started = Flag()
        let task = Task.detached {
            try DeepStack.run { () throws in
                started.set()
                let deadline = Date(timeIntervalSinceNow: 10)
                while !Task.isCancelled, Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.001)
                }
                try Task.checkCancellation()
            }
        }
        while !started.isSet {
            try await Task.sleep(nanoseconds: 1_000_000)
        }

        task.cancel()

        do {
            try await task.value
            XCTFail("Expected the run to throw CancellationError")
        } catch is CancellationError {}
    }

    func testTheSharedExecutorRunsJobsOnDeepThreads() async throws {
        let deep = try await withTaskExecutorPreference(DeepStackExecutor.readyShared()) {
            DeepStack.isCurrentThreadDeep
        }

        XCTAssertTrue(deep)
    }

    func testAnExecutorThatCannotStartItsFirstThreadCanRetry() async throws {
        let starts = Counter()
        let executor = DeepStackExecutor(threadLimit: 1) { stackSize, body in
            starts.increment() > 1 && DeepStack.startThread(stackSize, body)
        }
        XCTAssertThrowsError(try executor.ready()) { XCTAssertTrue($0 is DeepStackUnavailableError) }
        let deep = try await withTaskExecutorPreference(executor.ready()) { DeepStack.isCurrentThreadDeep }
        XCTAssertTrue(deep)
        XCTAssertEqual(starts.value, 2)
    }

    func testAnExecutorThatStartsOnlyOneThreadRunsEveryJobOnIt() async throws {
        let starts = Counter()
        let executor = DeepStackExecutor(threadLimit: 4) { stackSize, body in
            starts.increment() == 1 && DeepStack.startThread(stackSize, body)
        }

        let deep = try await withTaskExecutorPreference(executor.ready()) {
            await withTaskGroup(of: Bool.self) { group in
                for _ in 1 ... 8 {
                    group.addTask {
                        blockBriefly()
                        return DeepStack.isCurrentThreadDeep
                    }
                }
                return await group.reduce(into: []) { $0.append($1) }
            }
        }

        XCTAssertEqual(deep, Array(repeating: true, count: 8))
        XCTAssertGreaterThan(starts.value, 1, "the executor tried to start more threads")
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.withLock { value }
    }

    func set() {
        lock.withLock { value = true }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.withLock { count }
    }

    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

/// Blocks the calling thread for 5 ms, so jobs queue up behind it.
private func blockBriefly() {
    Thread.sleep(forTimeInterval: 0.005)
}
