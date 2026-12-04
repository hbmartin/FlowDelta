import Foundation

/// Runs the jobs of the tasks that prefer it on deep-stack threads, so the concurrent analysis's recursive passes
/// have the room `DeepStack` describes.
///
/// Jobs run on up to `threadLimit` threads with `DeepStack.stackSize`-byte stacks. A thread starts when more jobs
/// wait than threads are idle, and then runs jobs in order for the rest of the process. The first worker is
/// reserved before a caller schedules work. If the pool cannot grow, jobs wait for an existing worker.
package final class DeepStackExecutor: TaskExecutor, @unchecked Sendable {
    /// The executor the analysis prefers: up to a thread per processor.
    private static let shared = DeepStackExecutor(threadLimit: ProcessInfo.processInfo.activeProcessorCount)

    let threadLimit: Int
    private let startThread: DeepStack.ThreadStarter
    private let condition = NSCondition()
    private var jobs: [UnownedJob] = []
    private var nextJob = 0
    private var threadCount = 0
    private var idleCount = 0

    init(threadLimit: Int, startThread: @escaping DeepStack.ThreadStarter = DeepStack.startThread) {
        self.threadLimit = max(1, threadLimit)
        self.startThread = startThread
    }

    package static func readyShared() throws -> DeepStackExecutor {
        try shared.ready()
    }

    func ready() throws -> DeepStackExecutor {
        try Task.checkCancellation()
        condition.lock()
        defer { condition.unlock() }
        guard threadCount > 0 || startWorker() else { throw DeepStackUnavailableError() }
        return self
    }

    package func enqueue(_ job: consuming ExecutorJob) {
        condition.lock()
        precondition(threadCount > 0, "Call ready before scheduling deep-stack work")
        if jobs.count - nextJob >= idleCount, threadCount < threadLimit {
            _ = startWorker()
        }
        jobs.append(UnownedJob(job))
        condition.signal()
        condition.unlock()
    }

    /// Starts one worker while the condition is locked.
    private func startWorker() -> Bool {
        guard startThread(DeepStack.stackSize, { [self] in runJobs() }) else { return false }
        threadCount += 1
        return true
    }

    /// Runs queued jobs in order, waiting while there are none.
    private func runJobs() {
        while true {
            condition.lock()
            while nextJob == jobs.count {
                idleCount += 1
                condition.wait()
                idleCount -= 1
            }
            let job = jobs[nextJob]
            nextJob += 1
            if nextJob == jobs.count {
                jobs.removeAll(keepingCapacity: true)
                nextJob = 0
            }
            condition.unlock()
            DeepStack.drainingAutoreleasedObjects {
                job.runSynchronously(on: asUnownedTaskExecutor())
            }
        }
    }
}
