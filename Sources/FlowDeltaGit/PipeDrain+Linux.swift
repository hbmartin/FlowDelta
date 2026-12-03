#if os(Linux)
    import Foundation
    #if canImport(Glibc)
        import Glibc
    #elseif canImport(Musl)
        import Musl
    #endif

    // swift6-safety-justification: the worker owns the handle and consumer. The lock protects shared state.
    /// Uses a bounded poll on a worker thread. Rapid read-source teardown can crash Linux libdispatch
    /// (swiftlang/swift-corelibs-libdispatch#949).
    final class PipeDrain: @unchecked Sendable {
        typealias Consumer = (Data) throws -> Void

        private let handle: FileHandle
        private let consumer: Consumer?
        private let lock = NSLock()
        private var cancelled = false
        private var outcome: Result<Data, any Error>?
        private var waiters: [CheckedContinuation<Result<Data, any Error>, Never>] = []

        init(_ handle: FileHandle, consumer: Consumer? = nil) throws {
            try Self.setNonblocking(handle.fileDescriptor)
            self.handle = handle
            self.consumer = consumer
            Thread.detachNewThread { [self] in
                let result = Result { try drain() }
                try? handle.close()
                let waiting = lock.withLock {
                    outcome = result
                    let waiting = waiters
                    waiters.removeAll()
                    return waiting
                }
                for waiter in waiting {
                    waiter.resume(returning: result)
                }
            }
        }

        func cancel() {
            lock.withLock { cancelled = true }
        }

        func result() async -> Result<Data, any Error> {
            await withCheckedContinuation { continuation in
                let finished = lock.withLock {
                    if outcome == nil {
                        waiters.append(continuation)
                    }
                    return outcome
                }
                if let finished {
                    continuation.resume(returning: finished)
                }
            }
        }

        private func drain() throws -> Data {
            let fd = handle.fileDescriptor
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            var data = Data()
            while !lock.withLock({ cancelled }) {
                // Check cancellation even when a child of git keeps the write end open.
                let ready = poll(&descriptor, 1, 50)
                if ready < 0, errno != EINTR {
                    throw Self.readError()
                }
                guard ready > 0 else { continue }
                let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    let chunk = Data(buffer.prefix(count))
                    if let consumer {
                        try consumer(chunk)
                    } else {
                        data.append(chunk)
                    }
                } else if count == 0 {
                    break
                } else if errno != EAGAIN, errno != EINTR {
                    throw Self.readError()
                }
            }
            return data
        }
    }
#endif
