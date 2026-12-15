/// MD5 (RFC 1321) in pure Swift, to read the line checksums lcov writes. MD5 is broken as a cryptographic hash;
/// use it only to compare with digests other tools already wrote.
package enum MD5 {
    /// The 16-byte digest of `bytes`.
    package static func digest(_ bytes: some Sequence<UInt8>) -> [UInt8] {
        var message = Array(bytes)
        let bitCount = UInt64(message.count) &* 8
        // Pad with a one bit and zeros to 56 bytes past a block boundary, then append the 64-bit length, low byte
        // first.
        message.append(0x80)
        message.append(contentsOf: repeatElement(0, count: (120 - message.count % 64) % 64))
        message.append(contentsOf: (0 ..< 8).map { UInt8(truncatingIfNeeded: bitCount >> (8 * $0)) })

        var state = initialState
        var words = [UInt32](repeating: 0, count: 16)
        message.withUnsafeBufferPointer { buffer in
            for blockStart in stride(from: 0, to: buffer.count, by: 64) {
                compress(buffer[blockStart ..< blockStart + 64], into: &state, words: &words)
            }
        }
        return state.flatMap { word in (0 ..< 4).map { UInt8(truncatingIfNeeded: word >> (8 * $0)) } }
    }

    /// The lowercase hexadecimal digest of the UTF-8 encoding of `string`, as `md5sum` writes it.
    package static func hexDigest(of string: String) -> String {
        String(digest(string.utf8).flatMap { [hexDigits[Int($0 >> 4)], hexDigits[Int($0 & 0x0F)]] })
    }

    /// The digest of `bytes` in base64 without its `=` padding, as Perl's `Digest::MD5::md5_base64` writes it.
    package static func base64Digest(_ bytes: some Sequence<UInt8>) -> String {
        let digest = digest(bytes)
        var result = ""
        for start in stride(from: 0, to: digest.count, by: 3) {
            let chunk = digest[start ..< min(start + 3, digest.count)]
            let bits = chunk.enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (16 - 8 * $1.offset) }
            for index in 0 ... chunk.count {
                result.append(base64Alphabet[Int(bits >> (18 - 6 * index) & 0x3F)])
            }
        }
        return result
    }

    private static func compress(
        _ block: Slice<UnsafeBufferPointer<UInt8>>,
        into state: inout [UInt32],
        words: inout [UInt32]
    ) {
        var byte = block.startIndex
        for index in 0 ..< 16 {
            words[index] = UInt32(block[byte]) | UInt32(block[byte + 1]) << 8
                | UInt32(block[byte + 2]) << 16 | UInt32(block[byte + 3]) << 24
            byte += 4
        }

        // The working variables A through D of RFC 1321, section 3.4.
        var working = state
        for round in 0 ..< 64 {
            let (mixed, word): (UInt32, Int) = switch round / 16 {
            case 0: ((working[1] & working[2]) | (~working[1] & working[3]), round)
            case 1: ((working[1] & working[3]) | (working[2] & ~working[3]), (5 * round + 1) % 16)
            case 2: (working[1] ^ working[2] ^ working[3], (3 * round + 5) % 16)
            default: (working[2] ^ (working[1] | ~working[3]), (7 * round) % 16)
            }
            let sum = working[0] &+ mixed &+ sines[round] &+ words[word]
            working[0] = working[3]
            working[3] = working[2]
            working[2] = working[1]
            working[1] &+= sum.rotatedLeft(by: shifts[round / 16][round % 4])
        }
        for index in 0 ..< 4 {
            state[index] &+= working[index]
        }
    }

    private static let hexDigits = Array("0123456789abcdef")
    private static let base64Alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")

    private static let initialState: [UInt32] = [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476]

    /// The left rotations of each round, by quarter and then by round modulo 4.
    private static let shifts: [[UInt32]] = [[7, 12, 17, 22], [5, 9, 14, 20], [4, 11, 16, 23], [6, 10, 15, 21]]

    /// The integer part of 2^32 times the absolute sine of each round number from 1, as RFC 1321 tabulates it.
    private static let sines: [UInt32] = [
        0xD76A_A478, 0xE8C7_B756, 0x2420_70DB, 0xC1BD_CEEE, 0xF57C_0FAF, 0x4787_C62A, 0xA830_4613, 0xFD46_9501,
        0x6980_98D8, 0x8B44_F7AF, 0xFFFF_5BB1, 0x895C_D7BE, 0x6B90_1122, 0xFD98_7193, 0xA679_438E, 0x49B4_0821,
        0xF61E_2562, 0xC040_B340, 0x265E_5A51, 0xE9B6_C7AA, 0xD62F_105D, 0x0244_1453, 0xD8A1_E681, 0xE7D3_FBC8,
        0x21E1_CDE6, 0xC337_07D6, 0xF4D5_0D87, 0x455A_14ED, 0xA9E3_E905, 0xFCEF_A3F8, 0x676F_02D9, 0x8D2A_4C8A,
        0xFFFA_3942, 0x8771_F681, 0x6D9D_6122, 0xFDE5_380C, 0xA4BE_EA44, 0x4BDE_CFA9, 0xF6BB_4B60, 0xBEBF_BC70,
        0x289B_7EC6, 0xEAA1_27FA, 0xD4EF_3085, 0x0488_1D05, 0xD9D4_D039, 0xE6DB_99E5, 0x1FA2_7CF8, 0xC4AC_5665,
        0xF429_2244, 0x432A_FF97, 0xAB94_23A7, 0xFC93_A039, 0x655B_59C3, 0x8F0C_CC92, 0xFFEF_F47D, 0x8584_5DD1,
        0x6FA8_7E4F, 0xFE2C_E6E0, 0xA301_4314, 0x4E08_11A1, 0xF753_7E82, 0xBD3A_F235, 0x2AD7_D2BB, 0xEB86_D391
    ]
}

private extension UInt32 {
    func rotatedLeft(by count: UInt32) -> UInt32 {
        (self << count) | (self >> (32 - count))
    }
}
