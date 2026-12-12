import Foundation

/// Writes protobuf messages for tests: each call appends one field.
struct SCIPTestEncoder {
    private(set) var bytes: [UInt8] = []

    var data: Data {
        Data(bytes)
    }

    mutating func varint(_ number: Int, _ value: UInt64) {
        key(number, type: 0)
        append(value)
    }

    mutating func string(_ number: Int, _ value: String) {
        bytes(number, Array(value.utf8))
    }

    mutating func message(_ number: Int, _ build: (inout SCIPTestEncoder) -> Void) {
        var nested = SCIPTestEncoder()
        build(&nested)
        bytes(number, nested.bytes)
    }

    mutating func packed(_ number: Int, _ values: [Int32]) {
        var nested = SCIPTestEncoder()
        for value in values {
            nested.append(UInt64(bitPattern: Int64(value)))
        }
        bytes(number, nested.bytes)
    }

    mutating func bytes(_ number: Int, _ value: [UInt8]) {
        key(number, type: 2)
        append(UInt64(value.count))
        bytes += value
    }

    mutating func fixed32(_ number: Int) {
        key(number, type: 5)
        bytes += [1, 2, 3, 4]
    }

    mutating func fixed64(_ number: Int) {
        key(number, type: 1)
        bytes += [1, 2, 3, 4, 5, 6, 7, 8]
    }

    mutating func raw(_ value: [UInt8]) {
        bytes += value
    }

    private mutating func key(_ number: Int, type: Int) {
        append(UInt64(number << 3 | type))
    }

    private mutating func append(_ value: UInt64) {
        var remaining = value
        repeat {
            let byte = UInt8(remaining & 0x7F)
            remaining >>= 7
            bytes.append(remaining == 0 ? byte : byte | 0x80)
        } while remaining != 0
    }
}

/// An occurrence to encode: a range of 3 or 4 values, a symbol, and whether it is a definition.
struct TestOccurrence {
    let range: [Int32]
    let symbol: String
    var definition = false
}

/// An index with one document per entry, each with UTF-8 positions unless `encoding` says otherwise.
func testIndex(
    root: String? = nil,
    _ documents: [(path: String, occurrences: [TestOccurrence])],
    encoding: UInt64? = 1
) -> Data {
    var index = SCIPTestEncoder()
    index.message(1) { metadata in
        metadata.message(2) { $0.string(1, "test-indexer") }
        if let root {
            metadata.string(3, root)
        }
    }
    for document in documents {
        index.message(2) { encoder in
            encoder.string(4, "go")
            for occurrence in document.occurrences {
                encoder.message(2) { occurrenceEncoder in
                    occurrenceEncoder.packed(1, occurrence.range)
                    occurrenceEncoder.string(2, occurrence.symbol)
                    if occurrence.definition {
                        occurrenceEncoder.varint(3, 1)
                    }
                }
            }
            encoder.string(1, document.path)
            if let encoding {
                encoder.varint(6, encoding)
            }
        }
    }
    index.message(3) { $0.string(1, "external") }
    return index.data
}
