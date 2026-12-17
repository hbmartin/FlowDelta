/// Two spellings of one folder name that differ only in how its accent is composed, and a way to tell them apart in
/// an assertion.
///
/// Swift strings compare by canonical equivalence, so `caf\u{e9}` equals `cafe\u{301}`. To git they are two names.
enum PathSpellings {
    /// `café` with its accent decomposed: an `e`, then a combining acute accent.
    static let decomposed = "cafe\u{301}"
    /// `café` with its accent precomposed.
    static let precomposed = "caf\u{e9}"

    /// `text` with each scalar outside ASCII written as `\u{…}`, so two spellings that compare equal as strings
    /// read differently, and two results that compare equal are the same bytes.
    static func spelled(_ text: some StringProtocol) -> String {
        text.unicodeScalars.map { $0.isASCII ? String($0) : "\\u{\(String($0.value, radix: 16))}" }.joined()
    }
}
