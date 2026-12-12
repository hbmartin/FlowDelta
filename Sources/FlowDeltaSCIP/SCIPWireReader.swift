import Foundation

/// Why an index could not be read.
public enum SCIPDecodingError: Error, Equatable, LocalizedError {
    /// The data ends inside a field.
    case truncated
    /// A varint runs past ten bytes.
    case malformedVarint
    /// A field uses a wire type protobuf no longer allows, such as a group.
    case unsupportedWireType(Int)
    /// A string field holds bytes that are not UTF-8.
    case invalidText

    public var errorDescription: String? {
        switch self {
        case .truncated: "The SCIP index ends inside a field."
        case .malformedVarint: "The SCIP index holds a varint longer than ten bytes."
        case let .unsupportedWireType(type): "The SCIP index uses protobuf wire type \(type), which SCIP never writes."
        case .invalidText: "The SCIP index holds a string that is not UTF-8."
        }
    }
}

/// Reads the protobuf wire format: a message's fields in order, each a number and a wire type before its value.
/// Every read checks its bounds, so no input can read past the data.
struct SCIPWireReader {
    enum WireType: Int {
        case varint = 0
        case fixed64 = 1
        case lengthDelimited = 2
        case fixed32 = 5
    }

    private let bytes: [UInt8]
    private var position: Int
    private let end: Int

    init(_ bytes: [UInt8]) {
        self.init(bytes, range: 0 ..< bytes.count)
    }

    private init(_ bytes: [UInt8], range: Range<Int>) {
        self.bytes = bytes
        position = range.lowerBound
        end = range.upperBound
    }

    /// The next field's number and wire type, or nil at the end of the message.
    mutating func nextField() throws -> (number: Int, type: WireType)? {
        guard position < end else { return nil }
        let key = try varint()
        let rawType = Int(key & 7)
        guard let type = WireType(rawValue: rawType) else { throw SCIPDecodingError.unsupportedWireType(rawType) }
        return (Int(key >> 3), type)
    }

    mutating func varint() throws -> UInt64 {
        var result: UInt64 = 0
        for shift in stride(from: 0, to: 70, by: 7) {
            guard position < end else { throw SCIPDecodingError.truncated }
            let byte = bytes[position]
            position += 1
            result |= UInt64(byte & 0x7F) << UInt64(shift)
            if byte & 0x80 == 0 {
                return result
            }
        }
        throw SCIPDecodingError.malformedVarint
    }

    /// An `int32` field's value: a varint whose low 32 bits are the two's-complement value.
    mutating func int32() throws -> Int32 {
        try Int32(truncatingIfNeeded: varint())
    }

    /// The reader of a length-delimited field's bytes, which this reader moves past.
    mutating func message() throws -> SCIPWireReader {
        let length = try varint()
        guard length <= UInt64(end - position) else { throw SCIPDecodingError.truncated }
        let range = position ..< position + Int(length)
        position = range.upperBound
        return SCIPWireReader(bytes, range: range)
    }

    mutating func string() throws -> String {
        let field = try message()
        guard let text = String(bytes: field.bytes[field.position ..< field.end], encoding: .utf8) else {
            throw SCIPDecodingError.invalidText
        }
        return text
    }

    /// A `repeated int32` field's values: packed in one length-delimited field, or one value when unpacked.
    mutating func int32s(as type: WireType) throws -> [Int32] {
        guard type == .lengthDelimited else { return try [int32()] }
        var packed = try message()
        var values: [Int32] = []
        while packed.position < packed.end {
            try values.append(packed.int32())
        }
        return values
    }

    /// Moves past a field's value.
    mutating func skip(_ type: WireType) throws {
        let length: Int
        switch type {
        case .varint:
            _ = try varint()
            return
        case .fixed64:
            length = 8
        case .lengthDelimited:
            length = try Int(clamping: varint())
        case .fixed32:
            length = 4
        }
        guard length <= end - position else { throw SCIPDecodingError.truncated }
        position += length
    }
}
