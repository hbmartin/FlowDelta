import Dispatch
import Foundation

// swift6-safety-justification: the source's serial queue owns data and error until its cancellation handler
// signals the semaphore. The source itself can be cancelled from any thread.
/// Drains a pipe while it is readable. Cancellation closes the reader even if a helper still has the writer open.
final class PipeDrain: @unchecked Sendable {
    private let source: any DispatchSourceRead
    private let finished = DispatchSemaphore(value: 0)
    private var data = Data()
    private var error: POSIXError?

    init(_ handle: FileHandle) throws {
        let fd = handle.fileDescriptor
        try Self.setNonblocking(fd)
        let queue = DispatchQueue(label: "com.hbmartin.FlowDelta.pipe")
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [self] in readAvailable(fd) }
        source.setCancelHandler { [self] in
            try? handle.close()
            finished.signal()
        }
        source.activate()
    }

    static func setNonblocking(_ fd: Int32) throws {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            throw Self.readError()
        }
    }

    func cancel() {
        source.cancel()
    }

    func wait() throws -> Data {
        finished.wait()
        if let error {
            throw error
        }
        return data
    }

    private func readAvailable(_ fd: Int32) {
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if count > 0 {
            data.append(contentsOf: bytes.prefix(count))
        } else if count == 0 {
            cancel()
        } else if errno != EAGAIN, errno != EINTR {
            error = Self.readError()
            cancel()
        }
    }

    private static func readError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
