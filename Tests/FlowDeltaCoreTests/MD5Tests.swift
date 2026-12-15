#if canImport(CryptoKit)
    import CryptoKit
#endif
import FlowDeltaCore
import XCTest

final class MD5Tests: XCTestCase {
    private typealias Digest = FlowDeltaCore.MD5

    func testRFC1321Vectors() {
        // The test suite of RFC 1321, appendix A.5.
        let vectors = [
            ("", "d41d8cd98f00b204e9800998ecf8427e"),
            ("a", "0cc175b9c0f1b6a831c399e269772661"),
            ("abc", "900150983cd24fb0d6963f7d28e17f72"),
            ("message digest", "f96b697d7cb7938d525a2f31aaf161d0"),
            ("abcdefghijklmnopqrstuvwxyz", "c3fcd3d76192e4007dfb496cca67e13b"),
            (
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789",
                "d174ab98d277d9f5a5611c2c9f419d9f"
            ),
            (
                String(repeating: "1234567890", count: 8),
                "57edf4a22be3c955ac49da2e2107b67a"
            )
        ]
        for (message, digest) in vectors {
            XCTAssertEqual(Digest.hexDigest(of: message), digest, message)
        }
    }

    func testPaddingBoundaries() {
        // Lengths around the 56-byte length field and the 64-byte block, from `md5sum`.
        let expected = [
            55: "ef1772b6dff9a122358552954ad0df65",
            56: "3b0c8ac703f828b04c6c197006d17218",
            63: "b06521f39153d618550606be297466d5",
            64: "014842d480b571495a4a0363793f7367",
            65: "c743a45e0d2e6a95cb859adae0248435",
            119: "8a7bd0732ed6a28ce75f6dabc90e1613",
            120: "5f61c0ccad4cac44c75ff505e1f1e537"
        ]
        for (length, digest) in expected.sorted(by: { $0.key < $1.key }) {
            XCTAssertEqual(Digest.hexDigest(of: String(repeating: "a", count: length)), digest, "\(length) bytes")
        }
    }

    func testBase64DigestDropsThePaddingAsPerlWritesIt() {
        // From `printf '%s' … | openssl md5 -binary | base64 | tr -d '='`.
        XCTAssertEqual(Digest.base64Digest("".utf8), "1B2M2Y8AsgTpgAmY7PhCfg")
        XCTAssertEqual(Digest.base64Digest("let x = 1".utf8), "Y2tS7dm8HuHXQkpaDD6Aew")
        XCTAssertEqual(Digest.base64Digest("ab\r".utf8), "df5ynNo+d779XvEdqpfxhQ")
        for length in 0 ..< 70 {
            let encoded = Digest.base64Digest(String(repeating: "a", count: length).utf8)
            XCTAssertEqual(encoded.count, 22, "\(length) bytes")
            XCTAssertFalse(encoded.contains("="), "\(length) bytes")
        }
    }

    func testDigestReadsAnyByteSequence() {
        let text = "Grüße, 🌍 𝔘"
        let expected = Digest.digest(Array(text.utf8))

        XCTAssertEqual(expected.count, 16)
        XCTAssertEqual(Digest.digest(text.utf8), expected)
        XCTAssertEqual(Digest.digest(Data(text.utf8)), expected)
        XCTAssertEqual(Digest.digest(AnySequence(text.utf8)), expected)
        let hex = expected.map { byte in (byte < 16 ? "0" : "") + String(byte, radix: 16) }.joined()
        XCTAssertEqual(Digest.hexDigest(of: text), hex)
        XCTAssertEqual(
            Digest.base64Digest(text.utf8),
            Data(expected).base64EncodedString().replacingOccurrences(of: "=", with: "")
        )
    }

    func testMatchesCryptoKitOnApplePlatforms() throws {
        #if canImport(CryptoKit)
            var generator = SplitMix64(seed: 0xD16E57)
            for length in [0, 1, 3, 55, 56, 57, 63, 64, 65, 127, 128, 129, 1000, 4096, 65537] {
                let bytes = (0 ..< length).map { _ in UInt8(truncatingIfNeeded: generator.next()) }
                XCTAssertEqual(
                    Digest.digest(bytes),
                    Array(Insecure.MD5.hash(data: Data(bytes))),
                    "\(length) bytes"
                )
            }
        #else
            throw XCTSkip("CryptoKit is available only on Apple platforms")
        #endif
    }
}
