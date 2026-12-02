#if canImport(CryptoKit)
    import CryptoKit
#endif
import FlowDeltaCore
import XCTest

final class SHA256Tests: XCTestCase {
    private typealias Digest = FlowDeltaCore.SHA256

    func testNISTVectors() {
        XCTAssertEqual(
            Digest.hexDigest(of: ""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        XCTAssertEqual(
            Digest.hexDigest(of: "abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        XCTAssertEqual(
            Digest.hexDigest(of: "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        )
        XCTAssertEqual(
            Digest.hexDigest(
                of: "abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmn"
                    + "hijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu"
            ),
            "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1"
        )
        XCTAssertEqual(
            Digest.hexDigest(of: String(repeating: "a", count: 1_000_000)),
            "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
        )
    }

    func testPaddingBoundaries() {
        // Lengths around the 56-byte length field and the 64-byte block, from `shasum -a 256`.
        let expected = [
            55: "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318",
            56: "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a",
            63: "7d3e74a05d7db15bce4ad9ec0658ea98e3f06eeecf16b4c6fff2da457ddc2f34",
            64: "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb",
            65: "635361c48bb9eab14198e76ea8ab7f1a41685d6ad62aa9146d301d4f17eb0ae0",
            119: "31eba51c313a5c08226adf18d4a359cfdfd8d2e816b13f4af952f7ea6584dcfb",
            120: "2f3d335432c70b580af0e8e1b3674a7c020d683aa5f73aaaedfdc55af904c21c"
        ]
        for (length, digest) in expected.sorted(by: { $0.key < $1.key }) {
            XCTAssertEqual(Digest.hexDigest(of: String(repeating: "a", count: length)), digest, "\(length) bytes")
        }
    }

    func testDigestReadsAnyByteSequence() {
        let text = "Grüße, 🌍 𝔘"
        let expected = Digest.digest(Array(text.utf8))

        XCTAssertEqual(expected.count, 32)
        XCTAssertEqual(Digest.digest(text.utf8), expected)
        XCTAssertEqual(Digest.digest(Data(text.utf8)), expected)
        // A single-pass sequence without a count or contiguous storage reads the same bytes.
        XCTAssertEqual(Digest.digest(AnySequence(text.utf8)), expected)
        let hex = expected.map { byte in (byte < 16 ? "0" : "") + String(byte, radix: 16) }.joined()
        XCTAssertEqual(Digest.hexDigest(of: text), hex)
    }

    func testMatchesCryptoKitOnApplePlatforms() throws {
        #if canImport(CryptoKit)
            var generator = SplitMix64(seed: 0x5EED)
            for length in [0, 1, 3, 55, 56, 57, 63, 64, 65, 127, 128, 129, 1000, 4096, 65537] {
                let bytes = (0 ..< length).map { _ in UInt8(truncatingIfNeeded: generator.next()) }
                XCTAssertEqual(Digest.digest(bytes), Array(CryptoKit.SHA256.hash(data: Data(bytes))), "\(length) bytes")
            }
            let source = "struct Box<Item> { func render(_ item: Item) -> String { \"😀 \\(item)\" } }\n"
            XCTAssertEqual(Digest.digest(source.utf8), Array(CryptoKit.SHA256.hash(data: Data(source.utf8))))
        #else
            throw XCTSkip("CryptoKit is available only on Apple platforms")
        #endif
    }
}

/// A small deterministic generator, so the cross-check covers the same bytes on every run.
private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
