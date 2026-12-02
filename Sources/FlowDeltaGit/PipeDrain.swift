import Dispatch
import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

#if !os(Linux)

    // swift6-safety-justification: the source's serial queue owns data, failure, finished, waiters and the consumer's
    // state. The source itself can be cancelled from any thread.
    /// Drains a pipe while it is readable. Cancellation closes the reader even if a helper still has the writer open.
    final class PipeDrain: @unchecked Sendable {
        /// Receives each chunk as it is read, on the drain's queue. Throwing stops the drain with that error.
        typealias Consumer = (Data) throws -> Void

        private let source: any DispatchSourceRead
        private let queue = DispatchQueue(label: "com.hbmartin.FlowDelta.pipe")
        private let consumer: Consumer?
        private var data = Data()
        private var failure: (any Error)?
        private var finished = false
        private var waiters: [CheckedContinuation<Result<Data, any Error>, Never>] = []

        /// Starts draining `handle`. Without a consumer the drain keeps what it reads and `result()` returns it.
        init(_ handle: FileHandle, consumer: Consumer? = nil) throws {
            let fd = handle.fileDescriptor
            try Self.setNonblocking(fd)
            self.consumer = consumer
            source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [self] in readAvailable(fd) }
            source.setCancelHandler { [self] in
                try? handle.close()
                finished = true
                let outcome = outcome
                let waiting = waiters
                waiters = []
                for waiter in waiting {
                    waiter.resume(returning: outcome)
                }
            }
            source.activate()
        }

        func cancel() {
            source.cancel()
        }

        /// Waits until the pipe reaches its end, fails or is cancelled, and returns what was read or the failure.
        func result() async -> Result<Data, any Error> {
            await withCheckedContinuation { continuation in
                queue.async { [self] in
                    if finished {
                        continuation.resume(returning: outcome)
                    } else {
                        waiters.append(continuation)
                    }
                }
            }
        }

        private var outcome: Result<Data, any Error> {
            failure.map { .failure($0) } ?? .success(data)
        }

        private func readAvailable(_ fd: Int32) {
            var bytes = [UInt8](repeating: 0, count: 64 * 1024)
            let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                let chunk = Data(bytes.prefix(count))
                guard let consumer else {
                    data.append(chunk)
                    return
                }
                do {
                    try consumer(chunk)
                } catch {
                    failure = error
                    cancel()
                }
            } else if count == 0 {
                cancel()
            } else if errno != EAGAIN, errno != EINTR {
                failure = Self.readError()
                cancel()
            }
        }
    }

#endif

extension PipeDrain {
    static func setNonblocking(_ fd: Int32) throws {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            throw Self.readError()
        }
    }

    static func readError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
