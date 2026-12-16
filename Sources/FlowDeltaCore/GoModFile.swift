/// Reads the `module` directive of `go.mod` files, with the lexer and block grammar of `golang.org/x/mod/modfile`.
/// It is not a full go.mod parser: other directives are read past without being checked.
public enum GoModFile {
    /// The module path that `text`, the contents of a `go.mod` file, declares in its `module` directive, or nil when
    /// it declares none or the declaration is one this reader refuses.
    ///
    /// The reader follows the Go command as far as FlowDelta's tests (`GoModFileTests`) check it, against Go 1.27.5:
    /// each expectation with `go mod edit -json`, or, for a path the grammar accepts and the Go command refuses as
    /// malformed, with `go list -m`. It does not check everything the Go command does, and it differs in two known
    /// ways: `go mod edit -json` accepts some `module` directive arguments that this reader refuses, and this reader
    /// accepts a double-quoted path holding spaces, which `go list -m` refuses.
    ///
    /// The file is read so:
    ///
    /// - A `//` comment runs to the end of its line. It ends a word even right after a path, so
    ///   `module example.com/m// note` declares `example.com/m`.
    /// - The directive stands on a line of its own, as `module example.com/m`, or in a block: a line that ends with
    ///   `module (`, the path on a line of its own, and a line that is only `)`. Other directives and their blocks are
    ///   read past without being checked.
    /// - A double-quoted path is unquoted as Go's `strconv.Unquote` does, so `"example.com/\x6d"` declares
    ///   `example.com/m`.
    ///
    /// Nil when no `module` directive names a path, and when this reader refuses the declaration: a directive
    /// without a path or with more than one, more than one directive, an empty path, a backquoted path, a quote in a
    /// path outside double quotes, or a double-quoted path with an escape Go cannot read. Nil also when the file
    /// breaks Go's lexer or block syntax anywhere: a `/*` comment, a string that does not end on its line, a block
    /// that does not close, text after a block's `)`, or, outside comments and strings, a character other than a
    /// space, tab, carriage return or newline that Go's `unicode.IsPrint` rejects, such as a no-break space or a byte
    /// order mark.
    public static func modulePath(in text: String) -> String? {
        guard let lines = GoModLexer.lines(of: text), let directives = moduleDirectives(in: lines),
              directives.count == 1, directives[0].count == 1,
              let path = directives[0][0].modulePath, !path.isEmpty
        else { return nil }
        return path
    }

    /// The arguments of each `module` directive in `lines`, or nil when a block does not close or its `)` line holds
    /// more.
    ///
    /// A line that ends with `(` opens a block of the words before it, and one directive to a line follows up to the
    /// first line that starts with `)`; `( )` at the end of a line is an empty block. Go refuses a block whose verb
    /// has other words, so `module x (` counts as a `module` directive without a path.
    private static func moduleDirectives(in lines: [[GoModToken]]) -> [[GoModToken]]? {
        var directives: [[GoModToken]] = []
        var index = lines.startIndex
        while index < lines.endIndex {
            let line = lines[index]
            index += 1
            let isModule = line.first == .word("module")
            if line.count > 1, line.last == .open {
                guard let close = lines[index...].firstIndex(where: { $0.first == .close }), lines[close].count == 1
                else { return nil }
                if isModule {
                    directives += line.count == 2 ? Array(lines[index ..< close]) : [[]]
                }
                index = close + 1
            } else if line.count > 2, line.suffix(2) == [.open, .close] {
                if isModule, line.count > 3 {
                    directives.append([])
                }
            } else if isModule {
                directives.append(Array(line.dropFirst()))
            }
        }
        return directives
    }
}

/// A token of a `go.mod` file.
private enum GoModToken: Equatable {
    case word(String)
    /// A double-quoted string, unquoted, or nil when Go cannot unquote it.
    case quoted(String?)
    /// A backquoted string, which Go reserves.
    case backquoted
    case open
    case close
    /// `[`, `]`, `{`, `}` or `,`, as in a `retract` interval.
    case punctuation

    /// The path a `module` directive with this one argument declares, or nil when the Go command refuses it.
    var modulePath: String? {
        switch self {
        case let .word(word):
            word.unicodeScalars.contains { $0 == "\"" || $0 == "'" || $0 == "`" } ? nil : word
        case let .quoted(text):
            text
        case .backquoted, .open, .close, .punctuation:
            nil
        }
    }
}

/// Splits a `go.mod` file into lines of tokens as Go's lexer does, dropping comments and lines without tokens.
private struct GoModLexer {
    private let scalars: [Unicode.Scalar]
    private var position = 0

    private init(_ text: String) {
        scalars = Array(text.unicodeScalars)
    }

    /// The lines of `text` that hold tokens, or nil when Go's lexer refuses the file.
    static func lines(of text: String) -> [[GoModToken]]? {
        var lexer = GoModLexer(text)
        return lexer.lines()
    }

    private mutating func lines() -> [[GoModToken]]? {
        var lines: [[GoModToken]] = []
        var line: [GoModToken] = []
        while position < scalars.count {
            let scalar = scalars[position]
            switch scalar {
            case "\n":
                position += 1
                if !line.isEmpty {
                    lines.append(line)
                    line = []
                }
            case " ", "\t", "\r":
                position += 1
            case "(", ")", "[", "]", "{", "}", ",":
                position += 1
                line.append(scalar == "(" ? .open : scalar == ")" ? .close : .punctuation)
            case "\"", "`":
                guard let token = string() else { return nil }
                line.append(token)
            default:
                if hasPrefix("//") {
                    position = scalars[position...].firstIndex(of: "\n") ?? scalars.count
                    continue
                }
                guard let word = word() else { return nil }
                line.append(.word(word))
            }
        }
        return line.isEmpty ? lines : lines + [line]
    }

    private func hasPrefix(_ prefix: String) -> Bool {
        scalars[position...].starts(with: prefix.unicodeScalars)
    }

    /// The word at `position`, which ends before a `//` comment or a scalar a word cannot hold, or nil when it is
    /// empty or holds a `/*` comment.
    private mutating func word() -> String? {
        var word = String.UnicodeScalarView()
        while position < scalars.count, Self.isWordScalar(scalars[position]), !hasPrefix("//") {
            guard !hasPrefix("/*") else { return nil }
            word.append(scalars[position])
            position += 1
        }
        return word.isEmpty ? nil : String(word)
    }

    /// Whether a word can hold `scalar`: Go's `unicode.IsPrint` less the space, and less the punctuation that is a
    /// token of its own.
    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "(", ")", "[", "]", "{", "}", ",":
            false
        default:
            switch scalar.properties.generalCategory {
            case .spaceSeparator, .lineSeparator, .paragraphSeparator, .control, .format, .surrogate, .privateUse,
                 .unassigned:
                false
            default:
                true
            }
        }
    }

    /// The string at `position`, which must end on its line, or nil when it does not.
    private mutating func string() -> GoModToken? {
        let quote = scalars[position]
        position += 1
        var body: [Unicode.Scalar] = []
        while position < scalars.count, scalars[position] != "\n" {
            let scalar = scalars[position]
            position += 1
            if scalar == quote {
                return quote == "`" ? .backquoted : .quoted(GoStringLiteral.unquoted(body))
            }
            body.append(scalar)
            // A backslash in a double-quoted string keeps the scalar after it, even a quote.
            if scalar == "\\", quote == "\"", position < scalars.count, scalars[position] != "\n" {
                body.append(scalars[position])
                position += 1
            }
        }
        return nil
    }
}

/// Decodes the body of a double-quoted Go string as `strconv.Unquote` does.
private enum GoStringLiteral {
    /// The bytes of the escapes that name one character.
    private static let single: [Unicode.Scalar: UInt8] = [
        "a": 7, "b": 8, "f": 12, "n": 10, "r": 13, "t": 9, "v": 11, "\\": 92, "\"": 34
    ]

    /// The text of `body`, with its escapes decoded, or nil when an escape is invalid or the bytes are not UTF-8.
    static func unquoted(_ body: [Unicode.Scalar]) -> String? {
        var bytes: [UInt8] = []
        var index = body.startIndex
        while index < body.endIndex {
            let scalar = body[index]
            index += 1
            // The lexer keeps a backslash only with the scalar after it.
            guard scalar == "\\", index < body.endIndex else {
                bytes.append(contentsOf: String(scalar).utf8)
                continue
            }
            guard let (escaped, length) = escape(body[index...]) else { return nil }
            bytes += escaped
            index += length
        }
        return String(validating: bytes, as: UTF8.self)
    }

    /// The bytes of the escape that starts `rest`, just after its backslash, and how many scalars it spans, or nil
    /// when Go refuses it. `\xHH` and `\OOO` name one byte; `\uHHHH` and `\UHHHHHHHH` name a character.
    private static func escape(_ rest: ArraySlice<Unicode.Scalar>) -> (bytes: [UInt8], length: Int)? {
        let letter = rest[rest.startIndex]
        if let byte = single[letter] {
            return ([byte], 1)
        }
        let (digits, count, radix): (ArraySlice<Unicode.Scalar>, Int, UInt32) = switch letter {
        case "x": (rest.dropFirst(), 2, 16)
        case "0" ... "7": (rest, 3, 8)
        case "u": (rest.dropFirst(), 4, 16)
        case "U": (rest.dropFirst(), 8, 16)
        default: (rest, 0, 0)
        }
        guard count > 0, digits.count >= count, let value = number(digits.prefix(count), radix: radix) else {
            return nil
        }
        let length = count + (letter == "x" || letter == "u" || letter == "U" ? 1 : 0)
        guard letter == "u" || letter == "U" else {
            return value <= 0xFF ? ([UInt8(value)], length) : nil
        }
        return Unicode.Scalar(value).map { (Array(String($0).utf8), length) }
    }

    /// The value of `digits` in `radix`, or nil when one is not a digit of it.
    private static func number(_ digits: ArraySlice<Unicode.Scalar>, radix: UInt32) -> UInt32? {
        var value: UInt32 = 0
        for scalar in digits {
            let digit: UInt32 = switch scalar {
            case "0" ... "9": scalar.value - 48
            case "a" ... "f": scalar.value - 87
            case "A" ... "F": scalar.value - 55
            default: radix
            }
            guard digit < radix else { return nil }
            value = value * radix + digit
        }
        return value
    }
}
