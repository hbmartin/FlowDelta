/// A SCIP symbol read from its string form:
/// `<scheme> <manager> <package> <version> <descriptor>+`, or `local <id>` for a symbol local to its document.
///
/// Spaces inside the scheme and package parts are doubled. A descriptor is a namespace `name/`, a type `name#`, a
/// term `name.`, a method `name(disambiguator).`, a type parameter `[name]`, a parameter `(name)`, a meta `name:` or
/// a macro `name!`; a name that is not simple is quoted in backticks, with each backtick doubled.
public struct SCIPSymbol: Hashable, Sendable {
    public enum Suffix: Hashable, Sendable {
        case namespace, type, term, method, typeParameter, parameter, meta, macro
    }

    public struct Descriptor: Hashable, Sendable {
        public let name: String
        public let suffix: Suffix

        public init(name: String, suffix: Suffix) {
            self.name = name
            self.suffix = suffix
        }
    }

    public let scheme: String
    /// The package's manager, name and version; `.` stands for an empty part.
    public let package: [String]
    public let descriptors: [Descriptor]

    /// Whether the symbol is a function or method: its last descriptor is a method.
    public var isCallable: Bool {
        descriptors.last?.suffix == .method
    }

    /// The last descriptor's name, such as `add` for `… lib/impl#[Cart]add().`.
    public var name: String? {
        descriptors.last?.name
    }

    /// The symbol `text` spells, or nil for a local symbol or text that is not a symbol.
    public init?(_ text: String) {
        guard !text.hasPrefix("local ") else { return nil }
        var scanner = SymbolScanner(Array(text.unicodeScalars))
        var parts: [String] = []
        for _ in 0 ..< 4 {
            guard let part = scanner.spaceTerminatedPart() else { return nil }
            parts.append(part)
        }
        var descriptors: [Descriptor] = []
        while !scanner.isAtEnd {
            guard let descriptor = scanner.descriptor() else { return nil }
            descriptors.append(descriptor)
        }
        guard !parts[0].isEmpty, !descriptors.isEmpty else { return nil }
        scheme = parts[0]
        package = Array(parts.dropFirst())
        self.descriptors = descriptors
    }
}

private struct SymbolScanner {
    private let scalars: [Unicode.Scalar]
    private var position = 0

    init(_ scalars: [Unicode.Scalar]) {
        self.scalars = scalars
    }

    var isAtEnd: Bool {
        position >= scalars.count
    }

    private var current: Unicode.Scalar? {
        position < scalars.count ? scalars[position] : nil
    }

    /// A scheme or package part, up to a single space; a doubled space is a space in the part.
    mutating func spaceTerminatedPart() -> String? {
        var part = String.UnicodeScalarView()
        while let scalar = current {
            position += 1
            guard scalar == " " else {
                part.append(scalar)
                continue
            }
            guard current == " " else { return String(part) }
            part.append(" ")
            position += 1
        }
        return nil
    }

    mutating func descriptor() -> SCIPSymbol.Descriptor? {
        switch current {
        case "[":
            position += 1
            guard let name = name(), consume("]") else { return nil }
            return .init(name: name, suffix: .typeParameter)
        case "(":
            position += 1
            guard let name = name(), consume(")") else { return nil }
            return .init(name: name, suffix: .parameter)
        default:
            guard let name = name(), let mark = current else { return nil }
            position += 1
            guard mark == "(" else { return Self.suffix(marking: mark).map { .init(name: name, suffix: $0) } }
            // A method's disambiguator is a simple identifier, which may be empty.
            _ = simpleName()
            guard consume(")"), consume(".") else { return nil }
            return .init(name: name, suffix: .method)
        }
    }

    /// The suffix a descriptor's closing mark gives it, other than a method's.
    private static func suffix(marking mark: Unicode.Scalar) -> SCIPSymbol.Suffix? {
        switch mark {
        case "/": .namespace
        case "#": .type
        case ".": .term
        case ":": .meta
        case "!": .macro
        default: nil
        }
    }

    private mutating func name() -> String? {
        guard current == "`" else {
            let simple = simpleName()
            return simple.isEmpty ? nil : simple
        }
        position += 1
        var name = String.UnicodeScalarView()
        while let scalar = current {
            position += 1
            guard scalar == "`" else {
                name.append(scalar)
                continue
            }
            guard current == "`" else { return name.isEmpty ? nil : String(name) }
            name.append("`")
            position += 1
        }
        return nil
    }

    private mutating func simpleName() -> String {
        var name = String.UnicodeScalarView()
        while let scalar = current, Self.isIdentifierCharacter(scalar) {
            name.append(scalar)
            position += 1
        }
        return String(name)
    }

    private mutating func consume(_ scalar: Unicode.Scalar) -> Bool {
        guard current == scalar else { return false }
        position += 1
        return true
    }

    private static func isIdentifierCharacter(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || scalar == "+" || scalar == "-" || scalar == "$"
            || ("a" ... "z").contains(scalar) || ("A" ... "Z").contains(scalar) || ("0" ... "9").contains(scalar)
    }
}
