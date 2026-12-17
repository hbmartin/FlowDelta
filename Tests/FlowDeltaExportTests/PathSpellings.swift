/// Two spellings of one folder name that differ only in how its accent is composed, and a way to tell them apart in
/// an assertion.
///
/// Swift strings compare by canonical equivalence, so `caf\u{e9}` equals `cafe\u{301}`. To git they are two names.
enum PathSpellings {
    /// `café` with its accent decomposed: an `e`, then a combining acute accent.
    static let decomposed = "cafe\u{301}"
    /// `café` with its accent precomposed.
    static let precomposed = "caf\u{e9}"

    /// `text` with the precomposed `é` written as `\u{e9}` and the combining acute accent as `\u{301}`, so the two
    /// spellings, which compare equal as strings, read differently in an assertion.
    static func spelled(_ text: some StringProtocol) -> String {
        text.unicodeScalars.map { scalar in
            switch scalar.value {
            case 0xE9, 0x301: "\\u{\(String(scalar.value, radix: 16))}"
            default: String(scalar)
            }
        }.joined()
    }
}
