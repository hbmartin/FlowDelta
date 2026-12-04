import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// The system could not allocate a worker with enough stack for analysis.
public struct DeepStackUnavailableError: Error, Equatable, Sendable, CustomStringConvertible {
    public var description: String {
        "Could not start a FlowDelta analysis worker. Free system resources and retry."
    }

    public init() {}
}

/// Threads whose stacks hold FlowDelta's recursive passes over a syntax tree nested as deep as
/// `AnalysisLimits.maximumSyntaxDepth`.
///
/// Several passes over a syntax tree recurse once per nesting level, and encoding or decoding a report as JSON
/// recurses twice per level. Swift concurrency's and Dispatch's threads have 512 KB stacks on Darwin, and musl
/// gives a new thread 128 KB, so the analysis runs on threads it starts itself: the concurrent analysis on
/// `DeepStackExecutor`, and each synchronous entry point, and each `flowdelta` command, through `run`.
package enum DeepStack {
    /// The stack of every deep-stack thread. Measured on every `flowdelta` command, with every export, over calls,
    /// operators, `if`s and `else if`s in each language, and closures and member chains in Swift, nested just within
    /// the limit, an unoptimized build needs more than 3 MB and at most 4 MB, and an optimized one more than 768 KB
    /// and at most 1 MB, so 16 MB leaves four times the room. A stack is reserved address space; only the pages a
    /// pass touches are committed.
    package static let stackSize = 16 << 20

    /// Starts a detached thread with a `stackSize`-byte stack that runs `body`, and returns false when the system
    /// refuses to start it.
    package typealias ThreadStarter = @Sendable (_ stackSize: Int, _ body: @escaping @Sendable () -> Void) -> Bool

    /// Whether the calling thread is a deep-stack thread.
    package static var isCurrentThreadDeep: Bool {
        pthread_getspecific(threadKey) != nil
    }

    /// Runs `body` on a deep-stack thread of its own, blocks until it finishes, and returns its result or throws
    /// its error. A deep-stack thread runs `body` itself. If the system refuses a worker, throws before scheduling
    /// the body.
    ///
    /// Except on a deep-stack thread, `body` runs as a task of its own, so `Task.checkCancellation()` works inside
    /// it: the task starts cancelled when the calling task is, and is cancelled within about 20 ms when the calling
    /// task is cancelled later.
    package static func run<Value: Sendable>(
        _ body: @escaping @Sendable () throws -> Value,
        startThread: ThreadStarter = startThread
    ) throws -> Value {
        if isCurrentThreadDeep {
            return try body()
        }
        let runner = DeepStackRunner()
        guard startThread(stackSize, { runner.runUntilFinished() }) else {
            try Task.checkCancellation()
            throw DeepStackUnavailableError()
        }
        let result = ResultBox<Value>()
        let initiallyCancelled = Task.isCancelled
        let task = Task(executorPreference: runner) {
            if initiallyCancelled {
                withUnsafeCurrentTask { $0?.cancel() }
            }
            result.value = Result(catching: body)
            runner.finish()
        }
        let calledFromTask = withUnsafeCurrentTask { $0 != nil }
        while !runner.waitForExit(until: calledFromTask ? Date(timeIntervalSinceNow: 0.02) : nil) {
            if Task.isCancelled {
                task.cancel()
            }
        }
        return try result.value.get()
    }

    /// Starts a detached thread with POSIX threads, which report a thread that cannot start.
    package static let startThread: ThreadStarter = { stackSize, body in
        var attributes = pthread_attr_t()
        guard pthread_attr_init(&attributes) == 0 else { return false }
        defer { pthread_attr_destroy(&attributes) }
        guard pthread_attr_setstacksize(&attributes, stackSize) == 0,
              pthread_attr_setdetachstate(&attributes, Int32(PTHREAD_CREATE_DETACHED)) == 0
        else { return false }
        let context = Unmanaged.passRetained(ThreadBody(body)).toOpaque()
        #if canImport(Glibc)
            var thread = pthread_t()
        #else
            var thread: pthread_t?
        #endif
        // The entry point's argument is optional on Linux only; binding it to an optional reads it on both.
        let status = pthread_create(
            &thread,
            &attributes,
            { argument in
                let context: UnsafeMutableRawPointer? = argument
                if let context {
                    DeepStack.enter(Unmanaged<ThreadBody>.fromOpaque(context).takeRetainedValue())
                }
                return nil
            },
            context
        )
        guard status == 0 else {
            Unmanaged<ThreadBody>.fromOpaque(context).release()
            return false
        }
        return true
    }

    /// Runs `body` in an autorelease pool of its own where Foundation has one, so objects that Foundation
    /// autoreleases during one job do not live as long as the thread.
    static func drainingAutoreleasedObjects(_ body: () -> Void) {
        #if canImport(ObjectiveC)
            autoreleasepool(invoking: body)
        #else
            body()
        #endif
    }

    /// Marks the new thread as a deep-stack thread and runs its body.
    private static func enter(_ thread: ThreadBody) {
        _ = pthread_setspecific(threadKey, UnsafeRawPointer(bitPattern: 1))
        #if canImport(Darwin)
            _ = pthread_setname_np("FlowDelta analysis")
        #endif
        thread.body()
    }

    /// The thread-specific value that marks a deep-stack thread.
    private static let threadKey: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key, nil)
        return key
    }()
}

/// The body of a thread being started.
private final class ThreadBody: Sendable {
    let body: @Sendable () -> Void

    init(_ body: @escaping @Sendable () -> Void) {
        self.body = body
    }
}

/// The outcome of a `DeepStack.run` body, which the runner's thread writes before the caller reads it.
private final class ResultBox<Value>: @unchecked Sendable {
    var value: Result<Value, any Error>!
}

/// Runs the jobs of one `DeepStack.run` call on the thread that calls `runUntilFinished`, until the call's task
/// finishes.
private final class DeepStackRunner: TaskExecutor, @unchecked Sendable {
    private let condition = NSCondition()
    private var jobs: [UnownedJob] = []
    private var finished = false
    private var exited = false

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        condition.lock()
        jobs.append(job)
        condition.signal()
        condition.unlock()
    }

    /// Lets `runUntilFinished` return once it has no job left.
    func finish() {
        condition.lock()
        finished = true
        condition.signal()
        condition.unlock()
    }

    func runUntilFinished() {
        while true {
            condition.lock()
            while jobs.isEmpty, !finished {
                condition.wait()
            }
            guard !jobs.isEmpty else {
                exited = true
                condition.broadcast()
                condition.unlock()
                return
            }
            let job = jobs.removeFirst()
            condition.unlock()
            DeepStack.drainingAutoreleasedObjects {
                job.runSynchronously(on: asUnownedTaskExecutor())
            }
        }
    }

    /// Waits until `runUntilFinished` has returned, or until `deadline`, and returns whether it has.
    func waitForExit(until deadline: Date?) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while !exited {
            if let deadline {
                guard condition.wait(until: deadline) else { return exited }
            } else {
                condition.wait()
            }
        }
        return true
    }
}
