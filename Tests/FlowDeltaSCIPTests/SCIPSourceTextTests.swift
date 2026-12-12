@testable import FlowDeltaSCIP
import XCTest

/// Positions in each encoding SCIP allows, and what reads as a call.
final class SCIPSourceTextTests: XCTestCase {
    func testCharactersCountInTheDocumentsEncoding() {
        // `é` is two UTF-8 bytes and one UTF-16 unit; `🚀` four bytes, two units and one UTF-32 code point.
        let text = SCIPSourceText("ab\né🚀x\nlast")
        XCTAssertEqual(text.offset(line: 1, character: 0, encoding: .utf8), 3)
        XCTAssertEqual(text.offset(line: 1, character: 2, encoding: .utf8), 4)
        XCTAssertEqual(text.offset(line: 1, character: 6, encoding: .utf8), 6)
        XCTAssertNil(text.offset(line: 1, character: 1, encoding: .utf8), "inside é")
        XCTAssertNil(text.offset(line: 1, character: 4, encoding: .utf8), "inside 🚀")
        XCTAssertEqual(text.offset(line: 1, character: 3, encoding: .utf16), 6)
        XCTAssertEqual(text.offset(line: 1, character: 2, encoding: .utf32), 6)
        XCTAssertEqual(text.offset(line: 1, character: 2, encoding: .unspecified), 4, "counted as UTF-8")
        XCTAssertNil(text.offset(line: 0, character: 3, encoding: .utf16), "past the line")
        XCTAssertNil(text.offset(line: 0, character: 3, encoding: .utf8), "past the line")
        XCTAssertNil(text.offset(line: 3, character: 0, encoding: .utf8), "past the text")
        XCTAssertEqual(text.offset(line: 2, character: 4, encoding: .utf8), 12)
        let range = SCIPRange(startLine: 1, startCharacter: 2, endLine: 1, endCharacter: 6)
        XCTAssertEqual(text.offsets(of: range, encoding: .utf8).map(text.text), "🚀")
        XCTAssertNil(text.offsets(
            of: SCIPRange(startLine: 1, startCharacter: 6, endLine: 1, endCharacter: 2),
            encoding: .utf8
        ))
        XCTAssertNil(text.offsets(
            of: SCIPRange(startLine: 9, startCharacter: 0, endLine: 9, endCharacter: 1),
            encoding: .utf8
        ))
    }

    func testACallOpensAParenthesisPastBlanksAndTypeArguments() {
        func isCall(_ source: String) -> Bool {
            SCIPSourceText(source).isCall(after: 1)
        }
        XCTAssertTrue(isCall("f(x)"))
        XCTAssertTrue(isCall("f \n (x)"))
        XCTAssertTrue(isCall("f::<Vec<u8>>(x)"))
        XCTAssertTrue(isCall("f::<fn() -> u8>(x)"))
        XCTAssertTrue(isCall("f[int, string](x)"))
        XCTAssertFalse(isCall("f"))
        XCTAssertFalse(isCall("f.x"))
        XCTAssertFalse(isCall("f!(x)"))
        XCTAssertFalse(isCall("f::<u8"))
        XCTAssertFalse(isCall("f[int"))
        XCTAssertFalse(isCall("f::x(y)"))
    }
}
