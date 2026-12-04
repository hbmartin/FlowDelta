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

        let threads = DeepStack.run { () -> [ObjectIdentifier] in
            XCTAssertTrue(DeepStack.isCurrentThreadDeep)
            return [ObjectIdentifier(Thread.current), DeepStack.run { ObjectIdentifier(Thread.current) }]
        }

        XCTAssertNotEqual(threads[0], caller)
        XCTAssertEqual(threads[1], threads[0])
        XCTAssertThrowsError(try DeepStack.run { () throws -> Int in throw Failure.expected }) { error in
            XCTAssertEqual(error as? Failure, .expected)
        }
    }

    func testRunUsesTheCallingThreadWhenNoThreadStarts() {
        let caller = ObjectIdentifier(Thread.current)
        let refuse: DeepStack.ThreadStarter = { _, _ in false }

        let thread = DeepStack.run({ ObjectIdentifier(Thread.current) }, startThread: refuse)

        XCTAssertEqual(thread, caller)
    }

    func testRunStartsCancelledWhenTheCallingTaskIsCancelled() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return DeepStack.run { Task.isCancelled }
        }

        let cancelled = await task.value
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

    func testTheSharedExecutorRunsJobsOnDeepThreads() async {
        let deep = await withTaskExecutorPreference(DeepStackExecutor.shared) {
            DeepStack.isCurrentThreadDeep
        }

        XCTAssertTrue(deep)
    }

    func testAnExecutorThatCannotStartAThreadRunsItsJobsOnTheGlobalExecutor() async {
        let executor = DeepStackExecutor(threadLimit: 4) { _, _ in false }

        let results = await withTaskExecutorPreference(executor) {
            await withTaskGroup(of: Int.self) { group in
                for value in 1 ... 8 {
                    group.addTask { DeepStack.isCurrentThreadDeep ? -value : value }
                }
                return await group.reduce(0, +)
            }
        }

        XCTAssertEqual(results, 36)
    }

    func testAnExecutorThatStartsOnlyOneThreadRunsEveryJobOnIt() async {
        let starts = Counter()
        let executor = DeepStackExecutor(threadLimit: 4) { stackSize, body in
            starts.increment() == 1 && DeepStack.startThread(stackSize, body)
        }

        let deep = await withTaskExecutorPreference(executor) {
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
