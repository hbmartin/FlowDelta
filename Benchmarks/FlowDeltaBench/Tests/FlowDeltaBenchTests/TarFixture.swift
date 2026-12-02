@testable import FlowDeltaBenchKit
import Foundation

/// Writes small ustar archives byte by byte, so tests can build archives that a well-behaved `tar` would refuse to
/// create, such as members named `../escape.txt`.
enum TarFixture {
    enum Entry {
        case file(String, String)
        case directory(String)
        case symlink(String, target: String)
        case hardlink(String, target: String)
    }

    /// A gzip-compressed archive of `entries`.
    static func gzip(_ entries: [Entry], in directory: TemporaryDirectory) throws -> Data {
        let tar = directory.url.appendingPathComponent("fixture-\(UUID().uuidString).tar")
        try archive(entries).write(to: tar)
        let gzip = try XCTUnwrapTool("gzip")
        let result = try ProcessRunner.run(gzip, ["-n", "-c", tar.path])
        guard result.status == 0 else {
            throw FetchError.toolFailed(tool: "gzip", status: result.status, message: result.standardErrorText)
        }
        return result.standardOutput
    }

    static func archive(_ entries: [Entry]) -> Data {
        var data = Data()
        for entry in entries {
            switch entry {
            case let .file(name, text):
                let body = Data(text.utf8)
                data.append(header(name: name, size: body.count, type: "0", link: ""))
                data.append(body)
                data.append(Data(repeating: 0, count: (512 - body.count % 512) % 512))
            case let .directory(name):
                data.append(header(name: name, size: 0, type: "5", link: ""))
            case let .symlink(name, target):
                data.append(header(name: name, size: 0, type: "2", link: target))
            case let .hardlink(name, target):
                data.append(header(name: name, size: 0, type: "1", link: target))
            }
        }
        data.append(Data(repeating: 0, count: 1024))
        return data
    }

    private static func header(name: String, size: Int, type: Character, link: String) -> Data {
        var block = [UInt8](repeating: 0, count: 512)
        func put(_ text: String, at offset: Int, width: Int) {
            for (index, byte) in text.utf8.prefix(width).enumerated() {
                block[offset + index] = byte
            }
        }
        func octal(_ value: Int, width: Int) -> String {
            let digits = String(value, radix: 8)
            return String(repeating: "0", count: max(0, width - 1 - digits.count)) + digits
        }
        put(name, at: 0, width: 100)
        put(octal(type == "5" ? 0o755 : 0o644, width: 8), at: 100, width: 7)
        put(octal(0, width: 8), at: 108, width: 7)
        put(octal(0, width: 8), at: 116, width: 7)
        put(octal(size, width: 12), at: 124, width: 11)
        put(octal(1_700_000_000, width: 12), at: 136, width: 11)
        put(String(repeating: " ", count: 8), at: 148, width: 8)
        put(String(type), at: 156, width: 1)
        put(link, at: 157, width: 100)
        put("ustar", at: 257, width: 6)
        put("00", at: 263, width: 2)
        let checksum = block.reduce(0) { $0 + Int($1) }
        put(octal(checksum, width: 7), at: 148, width: 6)
        block[154] = 0
        block[155] = 0x20
        return Data(block)
    }
}

/// The path of a tool on `PATH`, or an error that names it.
func XCTUnwrapTool(_ name: String) throws -> URL {
    guard let url = ProcessRunner.locate(name) else {
        throw FetchError.toolNotFound(name)
    }
    return url
}
