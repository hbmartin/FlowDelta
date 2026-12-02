import Foundation

/// A JSON value of any shape, so a document can carry JSON whose Swift type this module does not know, such as an
/// export appendix (``FlowDeltaExportAppendix``).
///
/// Decoding reads a whole number that fits in `Int` as ``integer(_:)`` and any other number as ``number(_:)``.
/// Objects are dictionaries, so write them with `JSONEncoder.OutputFormatting.sortedKeys` for output that does not
/// depend on hashing.
public enum FlowDeltaJSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case integer(Int)
    case number(Double)
    case string(String)
    case array([FlowDeltaJSONValue])
    case object([String: FlowDeltaJSONValue])

    /// `value` as JSON: what `JSONEncoder` writes for it, read back.
    public init(encoding value: some Encodable) throws {
        self = try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(value))
    }

    /// The value read as `type`, as `JSONDecoder` reads it from this JSON.
    public func decode<Value: Decodable>(_ type: Value.Type) throws -> Value {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([Self].self) {
            self = .array(value)
        } else {
            self = try .object(container.decode([String: Self].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .integer(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }
}
