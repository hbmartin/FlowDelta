/// SHA-256 (FIPS 180-4) in pure Swift, so content keys need no platform cryptography library.
package enum SHA256 {
    /// The 32-byte digest of `bytes`.
    package static func digest(_ bytes: some Sequence<UInt8>) -> [UInt8] {
        var message = Array(bytes)
        let bitCount = UInt64(message.count) &* 8
        // Pad with a one bit and zeros to 56 bytes past a block boundary, then append the 64-bit length.
        message.append(0x80)
        message.append(contentsOf: repeatElement(0, count: (120 - message.count % 64) % 64))
        message.append(contentsOf: (0 ..< 8).map { UInt8(truncatingIfNeeded: bitCount >> (56 - 8 * $0)) })

        var state = initialState
        var schedule = [UInt32](repeating: 0, count: 64)
        message.withUnsafeBufferPointer { buffer in
            for blockStart in stride(from: 0, to: buffer.count, by: 64) {
                compress(buffer[blockStart ..< blockStart + 64], into: &state, schedule: &schedule)
            }
        }
        return state.flatMap { word in (0 ..< 4).map { UInt8(truncatingIfNeeded: word >> (24 - 8 * $0)) } }
    }

    /// The lowercase hexadecimal digest of the UTF-8 encoding of `string`.
    package static func hexDigest(of string: String) -> String {
        let digits = Array("0123456789abcdef")
        return String(digest(string.utf8).flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 0x0F)]] })
    }

    private static func compress(
        _ block: Slice<UnsafeBufferPointer<UInt8>>,
        into state: inout [UInt32],
        schedule: inout [UInt32]
    ) {
        var byte = block.startIndex
        for index in 0 ..< 16 {
            schedule[index] = UInt32(block[byte]) << 24 | UInt32(block[byte + 1]) << 16
                | UInt32(block[byte + 2]) << 8 | UInt32(block[byte + 3])
            byte += 4
        }
        for index in 16 ..< 64 {
            let early = schedule[index - 15]
            let late = schedule[index - 2]
            let sigma0 = early.rotatedRight(by: 7) ^ early.rotatedRight(by: 18) ^ (early >> 3)
            let sigma1 = late.rotatedRight(by: 17) ^ late.rotatedRight(by: 19) ^ (late >> 10)
            schedule[index] = schedule[index - 16] &+ sigma0 &+ schedule[index - 7] &+ sigma1
        }

        // The working variables a through h of FIPS 180-4, section 6.2.2.
        var working = state
        for round in 0 ..< 64 {
            let sum1 = working[4].rotatedRight(by: 6) ^ working[4].rotatedRight(by: 11)
                ^ working[4].rotatedRight(by: 25)
            let choice = (working[4] & working[5]) ^ (~working[4] & working[6])
            let first = working[7] &+ sum1 &+ choice &+ roundConstants[round] &+ schedule[round]
            let sum0 = working[0].rotatedRight(by: 2) ^ working[0].rotatedRight(by: 13)
                ^ working[0].rotatedRight(by: 22)
            let majority = (working[0] & working[1]) ^ (working[0] & working[2]) ^ (working[1] & working[2])
            let second = sum0 &+ majority
            for index in stride(from: 7, to: 0, by: -1) {
                working[index] = working[index - 1]
            }
            working[4] &+= first
            working[0] = first &+ second
        }
        for index in 0 ..< 8 {
            state[index] &+= working[index]
        }
    }

    private static let initialState: [UInt32] = [
        0x6A09_E667, 0xBB67_AE85, 0x3C6E_F372, 0xA54F_F53A, 0x510E_527F, 0x9B05_688C, 0x1F83_D9AB, 0x5BE0_CD19
    ]

    private static let roundConstants: [UInt32] = [
        0x428A_2F98, 0x7137_4491, 0xB5C0_FBCF, 0xE9B5_DBA5, 0x3956_C25B, 0x59F1_11F1, 0x923F_82A4, 0xAB1C_5ED5,
        0xD807_AA98, 0x1283_5B01, 0x2431_85BE, 0x550C_7DC3, 0x72BE_5D74, 0x80DE_B1FE, 0x9BDC_06A7, 0xC19B_F174,
        0xE49B_69C1, 0xEFBE_4786, 0x0FC1_9DC6, 0x240C_A1CC, 0x2DE9_2C6F, 0x4A74_84AA, 0x5CB0_A9DC, 0x76F9_88DA,
        0x983E_5152, 0xA831_C66D, 0xB003_27C8, 0xBF59_7FC7, 0xC6E0_0BF3, 0xD5A7_9147, 0x06CA_6351, 0x1429_2967,
        0x27B7_0A85, 0x2E1B_2138, 0x4D2C_6DFC, 0x5338_0D13, 0x650A_7354, 0x766A_0ABB, 0x81C2_C92E, 0x9272_2C85,
        0xA2BF_E8A1, 0xA81A_664B, 0xC24B_8B70, 0xC76C_51A3, 0xD192_E819, 0xD699_0624, 0xF40E_3585, 0x106A_A070,
        0x19A4_C116, 0x1E37_6C08, 0x2748_774C, 0x34B0_BCB5, 0x391C_0CB3, 0x4ED8_AA4A, 0x5B9C_CA4F, 0x682E_6FF3,
        0x748F_82EE, 0x78A5_636F, 0x84C8_7814, 0x8CC7_0208, 0x90BE_FFFA, 0xA450_6CEB, 0xBEF9_A3F7, 0xC671_78F2
    ]
}

private extension UInt32 {
    func rotatedRight(by count: UInt32) -> UInt32 {
        (self >> count) | (self << (32 - count))
    }
}
