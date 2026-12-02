import Crypto
import Foundation

/// Lowercase hexadecimal SHA-256 digests.
public enum SHA256Hex {
    public static func digest(of data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    public static func digest(of text: String) -> String {
        digest(of: Data(text.utf8))
    }

    /// Hashes a file in chunks, so large archives are never read into memory whole.
    public static func digest(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hex(hasher.finalize())
    }

    private static func hex(_ digest: some Sequence<UInt8>) -> String {
        let digits = Array("0123456789abcdef")
        var text = ""
        for byte in digest {
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 0x0F)])
        }
        return text
    }
}
