@testable import FlowDeltaSCIP
import XCTest

/// Reading SCIP's protobuf: the fields enrichment uses, every range encoding, and malformed data.
final class SCIPIndexTests: XCTestCase {
    func testAnIndexKeepsItsRootDocumentsAndOccurrences() throws {
        var encoder = SCIPTestEncoder()
        encoder.message(1) { metadata in
            metadata.varint(1, 0)
            metadata.string(3, "file:///workspace/app")
        }
        encoder.message(2) { document in
            // The path comes after the occurrences, as rust-analyzer writes it.
            document.message(2) { occurrence in
                occurrence.packed(1, [3, 4, 9])
                occurrence.string(2, "scip-go gomod example.org/app v1 `example.org/app`/Run().")
                occurrence.varint(3, 1)
                occurrence.fixed32(12)
                occurrence.fixed64(13)
            }
            document.message(2) { occurrence in
                occurrence.packed(1, [1, 2, 3, 4])
                occurrence.message(9) { range in
                    range.varint(1, 5)
                    range.varint(2, 6)
                    range.varint(3, 7)
                    range.varint(4, 8)
                }
                occurrence.string(2, "local 0")
            }
            document.message(2) { occurrence in
                occurrence.message(8) { range in
                    range.varint(1, 2)
                    range.varint(2, 0)
                    range.varint(3, 3)
                    range.varint(9, 1)
                }
                occurrence.string(2, "a b c d e.")
            }
            document.message(2) { occurrence in
                occurrence.varint(1, 0)
                occurrence.packed(1, [2])
                occurrence.varint(1, 3)
                occurrence.string(2, "local 1")
            }
            // An occurrence without a symbol or a complete range is dropped.
            document.message(2) { occurrence in
                occurrence.varint(1, 1)
                occurrence.string(2, "dropped")
            }
            document.message(2) { $0.packed(1, [0, 0, 1]) }
            document.string(1, "main.go")
            document.varint(6, 2)
            document.string(5, "text the index embeds")
        }
        encoder.message(2) { document in
            document.string(1, "other.go")
            document.message(2) { $0.packed(1, [0, 0, 1]) }
        }
        encoder.varint(9, 7)

        let index = try SCIPIndex(decoding: encoder.data) { $0 == "main.go" }

        XCTAssertEqual(index.projectRoot, "file:///workspace/app")
        XCTAssertEqual(index.documents, [SCIPDocument(
            relativePath: "main.go",
            positionEncoding: .utf16,
            occurrences: [
                SCIPOccurrence(
                    range: SCIPRange(startLine: 3, startCharacter: 4, endLine: 3, endCharacter: 9),
                    symbol: "scip-go gomod example.org/app v1 `example.org/app`/Run().",
                    roles: .definition
                ),
                SCIPOccurrence(
                    range: SCIPRange(startLine: 5, startCharacter: 6, endLine: 7, endCharacter: 8),
                    symbol: "local 0"
                ),
                SCIPOccurrence(
                    range: SCIPRange(startLine: 2, startCharacter: 0, endLine: 2, endCharacter: 3),
                    symbol: "a b c d e."
                ),
                SCIPOccurrence(
                    range: SCIPRange(startLine: 0, startCharacter: 2, endLine: 0, endCharacter: 3),
                    symbol: "local 1"
                )
            ]
        )])
    }

    func testRangesNeedThreeOrFourNonNegativeValues() {
        XCTAssertNil(SCIPRange(packed: [1, 2]))
        XCTAssertNil(SCIPRange(packed: [1, 2, 3, 4, 5]))
        XCTAssertNil(SCIPRange(packed: [1, -2, 3]))
        XCTAssertEqual(
            SCIPRange(packed: [1, 2, 3, 4]),
            SCIPRange(startLine: 1, startCharacter: 2, endLine: 3, endCharacter: 4)
        )
    }

    func testANegativeTypedRangeDropsItsOccurrence() throws {
        var encoder = SCIPTestEncoder()
        encoder.message(2) { document in
            document.string(1, "a.rs")
            document.message(2) { occurrence in
                occurrence.message(8) { $0.varint(2, UInt64(bitPattern: -1)) }
                occurrence.string(2, "a b c d e().")
            }
        }
        XCTAssertEqual(try SCIPIndex(decoding: encoder.data).documents.first?.occurrences, [])
    }

    func testMalformedDataThrows() {
        func decode(_ bytes: [UInt8]) throws {
            _ = try SCIPIndex(decoding: Data(bytes))
        }
        XCTAssertThrowsError(try decode([0x12, 0x05, 0x01])) { XCTAssertEqual($0 as? SCIPDecodingError, .truncated) }
        XCTAssertThrowsError(try decode([0x08])) { XCTAssertEqual($0 as? SCIPDecodingError, .truncated) }
        XCTAssertThrowsError(try decode([0x08] + Array(repeating: 0xFF, count: 11))) {
            XCTAssertEqual($0 as? SCIPDecodingError, .malformedVarint)
        }
        XCTAssertThrowsError(try decode([0x0B])) { XCTAssertEqual($0 as? SCIPDecodingError, .unsupportedWireType(3)) }
        XCTAssertThrowsError(try decode([0x0D, 0x01])) { XCTAssertEqual($0 as? SCIPDecodingError, .truncated) }
        XCTAssertThrowsError(try decode([0x0A, 0x03, 0x1A, 0x01, 0xFF])) {
            XCTAssertEqual($0 as? SCIPDecodingError, .invalidText)
        }
        XCTAssertEqual(
            SCIPDecodingError.unsupportedWireType(3).errorDescription,
            "The SCIP index uses protobuf wire type 3, which SCIP never writes."
        )
        for error in [SCIPDecodingError.truncated, .malformedVarint, .invalidText] {
            XCTAssertNotNil(error.errorDescription)
        }
    }

    func testAnEmptyIndexHasNoDocuments() throws {
        let index = try SCIPIndex(decoding: Data())
        XCTAssertNil(index.projectRoot)
        XCTAssertEqual(index.documents, [])
    }
}
