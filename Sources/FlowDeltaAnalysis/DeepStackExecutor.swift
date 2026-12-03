import Foundation

/// Runs the concurrent analysis's jobs on threads whose stacks hold the recursive passes over a syntax tree nested
/// as deep as `AnalysisLimits.maximumSyntaxDepth`.
///
/// Swift concurrency's own threads, like Dispatch's, have 512 KB stacks on Darwin. Several passes over a syntax tree
/// recurse once per nesting level, and an unoptimized build spends up to about 15 KB of stack per level, an
/// optimized one about 3 KB, so a tree within the nesting limit can still overflow such a stack. Jobs that prefer
/// this executor run instead on up to `threadLimit` threads with `stackSize`-byte stacks. A thread starts when more
/// jobs wait than threads are idle, and then runs jobs in order for the rest of the process.
final class DeepStackExecutor: TaskExecutor, @unchecked Sendable {
    /// The executor the concurrent analysis prefers: a thread per processor, each with a 64 MB stack, about twenty
    /// times what an unoptimized build needs at the nesting limit. A stack is reserved address space; only the pages
    /// a pass touches are committed.
    static let shared = DeepStackExecutor(
        threadLimit: ProcessInfo.processInfo.activeProcessorCount,
        stackSize: 64 << 20
    )

    let threadLimit: Int
    let stackSize: Int
    private let condition = NSCondition()
    private var jobs: [UnownedJob] = []
    private var nextJob = 0
    private var threadCount = 0
    private var idleCount = 0

    init(threadLimit: Int, stackSize: Int) {
        self.threadLimit = max(1, threadLimit)
        self.stackSize = stackSize
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        condition.lock()
        jobs.append(job)
        if jobs.count - nextJob > idleCount, threadCount < threadLimit {
            threadCount += 1
            let thread = Thread { [self] in runJobs() }
            thread.stackSize = stackSize
            thread.name = "FlowDelta analysis"
            thread.start()
        }
        condition.signal()
        condition.unlock()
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
            job.runSynchronously(on: asUnownedTaskExecutor())
        }
    }
}
