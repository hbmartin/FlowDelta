import Foundation

/// The part of a SCIP index (`scip.proto`) that call-graph enrichment reads: each document's path, position
/// encoding and occurrences. Other fields, such as symbol information and documentation, are skipped.
public struct SCIPIndex: Hashable, Sendable {
    /// The URI of the directory the documents' paths are relative to, such as `file:///src/cart`.
    public var projectRoot: String?
    public var documents: [SCIPDocument]

    public init(projectRoot: String? = nil, documents: [SCIPDocument]) {
        self.projectRoot = projectRoot
        self.documents = documents
    }

    /// Reads an index, keeping only the documents whose relative path `keeps` accepts; the others are skipped
    /// without decoding their occurrences.
    public init(decoding data: Data, keepingDocuments keeps: (String) -> Bool = { _ in true }) throws {
        var reader = SCIPWireReader([UInt8](data))
        var projectRoot: String?
        var documents: [SCIPDocument] = []
        while let (number, type) = try reader.nextField() {
            switch (number, type) {
            case (1, .lengthDelimited):
                var metadata = try reader.message()
                while let (field, fieldType) = try metadata.nextField() {
                    if field == 3, fieldType == .lengthDelimited {
                        projectRoot = try metadata.string()
                    } else {
                        try metadata.skip(fieldType)
                    }
                }
            case (2, .lengthDelimited):
                var document = try reader.message()
                if let decoded = try SCIPDocument(decoding: &document, keeping: keeps) {
                    documents.append(decoded)
                }
            default:
                try reader.skip(type)
            }
        }
        self.init(projectRoot: projectRoot, documents: documents)
    }
}

/// How a document's `character` values count: in UTF-8, UTF-16 or UTF-32 code units from the start of the line.
public enum SCIPPositionEncoding: Int, Hashable, Sendable {
    /// Not given: rust-analyzer and scip-go count UTF-8 bytes, which readers try first.
    case unspecified = 0
    case utf8 = 1
    case utf16 = 2
    case utf32 = 3
}

public struct SCIPDocument: Hashable, Sendable {
    /// The path from the index's project root, with `/` separators.
    public var relativePath: String
    public var positionEncoding: SCIPPositionEncoding
    public var occurrences: [SCIPOccurrence]

    public init(relativePath: String, positionEncoding: SCIPPositionEncoding = .utf8, occurrences: [SCIPOccurrence]) {
        self.relativePath = relativePath
        self.positionEncoding = positionEncoding
        self.occurrences = occurrences
    }

    /// The document `reader` holds, or nil when `keeps` rejects its path. The path may come after the occurrences,
    /// so their bytes are kept until it is known.
    init?(decoding reader: inout SCIPWireReader, keeping keeps: (String) -> Bool) throws {
        var path: String?
        var encoding = SCIPPositionEncoding.unspecified
        var occurrenceReaders: [SCIPWireReader] = []
        while let (number, type) = try reader.nextField() {
            switch (number, type) {
            case (1, .lengthDelimited):
                path = try reader.string()
            case (2, .lengthDelimited):
                try occurrenceReaders.append(reader.message())
            case (6, .varint):
                let value = try reader.varint()
                encoding = Int(exactly: value).flatMap(SCIPPositionEncoding.init(rawValue:)) ?? .unspecified
            default:
                try reader.skip(type)
            }
        }
        guard let path, keeps(path) else { return nil }
        var occurrences: [SCIPOccurrence] = []
        occurrences.reserveCapacity(occurrenceReaders.count)
        for var occurrence in occurrenceReaders {
            if let decoded = try SCIPOccurrence(decoding: &occurrence) {
                occurrences.append(decoded)
            }
        }
        self.init(relativePath: path, positionEncoding: encoding, occurrences: occurrences)
    }
}

/// The roles an occurrence plays, `scip.proto`'s `SymbolRole` bits.
public struct SCIPSymbolRoles: OptionSet, Hashable, Sendable {
    public let rawValue: Int32

    public init(rawValue: Int32) {
        self.rawValue = rawValue
    }

    public static let definition = SCIPSymbolRoles(rawValue: 0x1)
    public static let importRole = SCIPSymbolRoles(rawValue: 0x2)
    public static let writeAccess = SCIPSymbolRoles(rawValue: 0x4)
    public static let readAccess = SCIPSymbolRoles(rawValue: 0x8)
    public static let generated = SCIPSymbolRoles(rawValue: 0x10)
    public static let test = SCIPSymbolRoles(rawValue: 0x20)
    public static let forwardDefinition = SCIPSymbolRoles(rawValue: 0x40)
}

/// A half-open range of 0-based lines and characters, its characters counted in the document's encoding.
public struct SCIPRange: Hashable, Sendable {
    public var startLine: Int
    public var startCharacter: Int
    public var endLine: Int
    public var endCharacter: Int

    public init(startLine: Int, startCharacter: Int, endLine: Int, endCharacter: Int) {
        self.startLine = startLine
        self.startCharacter = startCharacter
        self.endLine = endLine
        self.endCharacter = endCharacter
    }

    /// The range of a packed `repeated int32` field: `[line, start, end]` or `[startLine, start, endLine, end]`.
    init?(packed values: [Int32]) {
        let numbers = values.map(Int.init)
        switch numbers.count {
        case 3: self.init(
                startLine: numbers[0],
                startCharacter: numbers[1],
                endLine: numbers[0],
                endCharacter: numbers[2]
            )
        case 4: self.init(
                startLine: numbers[0],
                startCharacter: numbers[1],
                endLine: numbers[2],
                endCharacter: numbers[3]
            )
        default: return nil
        }
        guard numbers.allSatisfy({ $0 >= 0 }) else { return nil }
    }
}

public struct SCIPOccurrence: Hashable, Sendable {
    public var range: SCIPRange
    /// The symbol's string form (`SCIPSymbol`), or `local N` for a symbol local to the document.
    public var symbol: String
    public var roles: SCIPSymbolRoles

    public init(range: SCIPRange, symbol: String, roles: SCIPSymbolRoles = []) {
        self.range = range
        self.symbol = symbol
        self.roles = roles
    }

    /// The occurrence `reader` holds, or nil when it has no symbol or no well-formed range. A typed range
    /// (`single_line_range`, `multi_line_range`) takes precedence over the deprecated packed one.
    init?(decoding reader: inout SCIPWireReader) throws {
        var rangeValues: [Int32] = []
        var typed: SCIPRange?
        var symbol = ""
        var roles: Int32 = 0
        while let (number, type) = try reader.nextField() {
            switch (number, type) {
            case (1, .lengthDelimited), (1, .varint):
                try rangeValues.append(contentsOf: reader.int32s(as: type))
            case (2, .lengthDelimited):
                symbol = try reader.string()
            case (3, .varint):
                roles = try reader.int32()
            case (8, .lengthDelimited):
                typed = try Self.typedRange(reader.message(), multiLine: false)
            case (9, .lengthDelimited):
                typed = try Self.typedRange(reader.message(), multiLine: true)
            default:
                try reader.skip(type)
            }
        }
        guard !symbol.isEmpty, let range = typed ?? SCIPRange(packed: rangeValues) else { return nil }
        self.init(range: range, symbol: symbol, roles: SCIPSymbolRoles(rawValue: roles))
    }

    /// A `SingleLineRange` (line 1, start 2, end 3) or a `MultiLineRange` (start line 1, start 2, end line 3,
    /// end 4); nil when a value is negative.
    private static func typedRange(_ message: SCIPWireReader, multiLine: Bool) throws -> SCIPRange? {
        var reader = message
        var values = [0, 0, 0, 0]
        while let (number, type) = try reader.nextField() {
            guard type == .varint, (1 ... (multiLine ? 4 : 3)).contains(number) else {
                try reader.skip(type)
                continue
            }
            values[number - 1] = try Int(reader.int32())
        }
        guard values.allSatisfy({ $0 >= 0 }) else { return nil }
        return multiLine
            ? SCIPRange(startLine: values[0], startCharacter: values[1], endLine: values[2], endCharacter: values[3])
            : SCIPRange(startLine: values[0], startCharacter: values[1], endLine: values[0], endCharacter: values[2])
    }
}
