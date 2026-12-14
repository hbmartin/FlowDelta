/// Splits rendered Rust type paths at their outer delimiters, keeping nested expressions and literal payloads.
struct RustTypeSpelling {
    private let characters: [Character]

    init(_ text: String) {
        characters = Array(text)
    }

    var count: Int {
        characters.count
    }

    func text(_ range: Range<Int>) -> String {
        String(characters[range])
    }

    func matches(_ text: String, at index: Int) -> Bool {
        characters[index...].starts(with: text)
    }

    func topLevelOffsets() -> [Int] {
        var result: [Int] = []
        var brackets: [Character] = []
        var index = 0
        while index < count {
            if let end = literalEnd(at: index) {
                index = end
                continue
            }
            let character = characters[index]
            if brackets.isEmpty {
                result.append(index)
            }
            switch character {
            case "(", "[", "{":
                brackets.append(character)
            case "<" where brackets.last == nil || brackets.last == "<":
                brackets.append(character)
            case ")" where brackets.last == "(", "]" where brackets.last == "[", "}" where brackets.last == "{":
                brackets.removeLast()
            case ">" where brackets.last == "<" && (index == 0 || characters[index - 1] != "-"):
                brackets.removeLast()
            default:
                break
            }
            index += 1
        }
        return result
    }

    func topLevelWord(_ word: String) -> Range<Int>? {
        let length = word.count
        guard let start = topLevelOffsets().first(where: { index in
            let end = index + length
            return matches(word, at: index)
                && (index == 0 || !Self.word(characters[index - 1]))
                && (end == count || !Self.word(characters[end]))
                && (index < 2 || !matches("r#", at: index - 2))
        }) else { return nil }
        return start ..< start + length
    }

    func trimmed(_ range: Range<Int>) -> String {
        let slice = characters[range]
        guard let start = slice.firstIndex(where: { !$0.isWhitespace }),
              let end = slice.lastIndex(where: { !$0.isWhitespace })
        else { return "" }
        return String(slice[start ... end])
    }

    func normalized(_ range: Range<Int>, omitting: Set<Int> = []) -> String {
        var result = ""
        var pendingSpace = false
        var index = range.lowerBound
        while index < range.upperBound {
            if omitting.contains(index) {
                index += 1
                continue
            }
            if let end = literalEnd(at: index), end <= range.upperBound {
                result += text(index ..< end)
                index = end
                pendingSpace = false
                continue
            }
            let character = characters[index]
            if character.isWhitespace {
                pendingSpace = true
            } else {
                if pendingSpace, let last = result.last, Self.word(last), Self.word(character) {
                    result.append(" ")
                }
                result.append(character)
                pendingSpace = false
            }
            index += 1
        }
        return result
    }

    private static func word(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    private func literalEnd(at index: Int) -> Int? {
        let character = characters[index]
        if character == "r" {
            var quote = index + 1
            while quote < count, characters[quote] == "#" {
                quote += 1
            }
            guard quote < count, characters[quote] == "\"" else { return nil }
            let terminator = "\"" + String(repeating: "#", count: quote - index - 1)
            return (quote + 1 ..< count).first { matches(terminator, at: $0) }
                .map { $0 + terminator.count } ?? count
        }
        if character == "'" {
            guard index + 2 < count else { return nil }
            if characters[index + 2] == "'" {
                return index + 3
            }
            guard characters[index + 1] == "\\" else { return nil }
        } else if character != "\"" {
            return nil
        }
        var cursor = index + 1
        while cursor < count {
            if characters[cursor] == character {
                return cursor + 1
            }
            cursor += characters[cursor] == "\\" ? 2 : 1
        }
        return count
    }
}
