import FlowDeltaCore
import Foundation

/// A blob to read from the object database, and the path that names it in errors.
struct GitBlobRequest: Equatable, Sendable {
    let objectID: String
    let path: String
}

/// Reads blobs through one `git cat-file --batch` process.
struct GitObjectBatch: Sendable {
    static let arguments = ["cat-file", "--batch"]

    let runner: GitCommandRunner
    let repositoryURL: URL

    /// Returns each blob's UTF-8 text in request order.
    ///
    /// The blob limit is checked against each object's header before its body is read, and git is terminated as soon
    /// as one blob is too large. The first problem in request order is the one reported, ahead of git's own error
    /// when git also fails. Blobs are read raw, without textconv or other filters.
    func texts(for requests: [GitBlobRequest], limit: Int) async throws -> [String] {
        guard !requests.isEmpty else { return [] }
        let parser = CatFileBatchParser(requests: requests, limit: limit)
        let input = Data(requests.map { "\($0.objectID)\n" }.joined().utf8)
        let result = try await runner.execute(Self.arguments, in: repositoryURL, input: input, consumer: parser.consume)
        return try parser.finish(result)
    }
}

// swift6-safety-justification: the pipe drain calls consume on its serial queue, and finish runs only after the drain
// has finished.
/// Splits `git cat-file --batch` output into objects as it arrives.
final class CatFileBatchParser: @unchecked Sendable {
    private let requests: [GitBlobRequest]
    private let limit: Int
    private var buffer: [UInt8] = []
    private var start = 0
    private var pendingSize: Int?
    private var texts: [String] = []
    private var problem: GitRevisionProviderError?

    init(requests: [GitBlobRequest], limit: Int) {
        self.requests = requests
        self.limit = limit
        texts.reserveCapacity(requests.count)
    }

    /// Consumes a chunk of output. Throws `blobLimitExceeded` as soon as a header announces an oversized blob, so the
    /// caller can stop git before it sends the body.
    func consume(_ chunk: Data) throws {
        guard problem == nil else { return }
        buffer.append(contentsOf: chunk)
        do {
            while texts.count < requests.count, try parseNext() {}
        } catch let error as GitRevisionProviderError {
            problem = error
            if case .blobLimitExceeded = error {
                throw error
            }
        }
        if start > 0, start >= buffer.count / 2 {
            buffer.removeFirst(start)
            start = 0
        }
    }

    /// Returns the texts once git has exited. Throws the first problem the output had, with git's exit status, then
    /// git's own failure, then output that ended early.
    func finish(_ result: GitProcessResult) throws -> [String] {
        if case let .gitFailed(arguments, _, message)? = problem {
            throw GitRevisionProviderError.gitFailed(arguments: arguments, status: result.status, message: message)
        }
        if let problem {
            throw problem
        }
        _ = try result.requireSuccess(GitObjectBatch.arguments)
        guard texts.count == requests.count else {
            throw failure("Output ended before \(requests[texts.count].path)")
        }
        return texts
    }

    /// Parses one header or body. Returns false when more output is needed.
    private func parseNext() throws -> Bool {
        let request = requests[texts.count]
        guard let size = pendingSize else {
            guard let newline = buffer[start...].firstIndex(of: UInt8(ascii: "\n")) else { return false }
            let header = String(bytes: buffer[start ..< newline], encoding: .utf8) ?? "<non-UTF-8>"
            start = newline + 1
            pendingSize = try size(fromHeader: header, for: request)
            return true
        }
        guard buffer.count - start > size else { return false }
        guard buffer[start + size] == UInt8(ascii: "\n") else {
            throw failure("Malformed object body for \(request.path)")
        }
        let body = Data(buffer[start ..< start + size])
        start += size + 1
        pendingSize = nil
        guard let text = String(data: body, encoding: .utf8) else {
            throw GitRevisionProviderError.invalidUTF8(context: request.path)
        }
        texts.append(text)
        return true
    }

    private func size(fromHeader header: String, for request: GitBlobRequest) throws -> Int {
        let fields = header.split(separator: " ")
        if fields.count == 2, fields[1] == "missing" {
            throw failure("\(fields[0]) missing for \(request.path)")
        }
        guard fields.count == 3, fields[1] == "blob", let size = Int(fields[2]), size >= 0 else {
            throw failure("Malformed object header: \(header)")
        }
        guard size <= limit else {
            throw GitRevisionProviderError.blobLimitExceeded(path: request.path, limit: limit, actual: size)
        }
        return size
    }

    /// Output that does not answer the requests. `finish` replaces the status with git's exit status.
    private func failure(_ message: String) -> GitRevisionProviderError {
        .gitFailed(arguments: GitObjectBatch.arguments, status: 0, message: message)
    }
}
