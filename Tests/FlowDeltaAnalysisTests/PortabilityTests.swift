@testable import FlowDeltaAnalysis
import FlowDeltaCore
@testable import FlowDeltaParse
import XCTest

/// Pins results that once came from Objective-C bridging or CryptoKit, so the portable code keeps them.
final class PortabilityTests: XCTestCase {
    func testLoopHeaderSourceSlicesNonBMPText() throws {
        let text = """
        const banner = "🎉𝔘";
        while (label !== "😀👍🏽e\u{301}🇺🇸") { label = next("🙂") }
        do { step("𝔘") } while (mark === "𝔘🎉");
        """
        let snapshot = SourceSnapshot(
            path: "loops.js", revision: RevisionIdentity("target"), language: .javascript, text: text
        )
        let root = try SourceSyntaxParser().parse(snapshot).root
        let profile = LanguageProfile.profile(for: .javascript)
        let whileLoop = try XCTUnwrap(root.firstDescendant(kind: "while_statement"))
        let doLoop = try XCTUnwrap(root.firstDescendant(kind: "do_statement"))

        let whileHeader = whileLoop.flowLoopHeaderSource(in: profile)
        let doHeader = doLoop.flowLoopHeaderSource(in: profile)

        XCTAssertEqual(whileHeader.map(\.text), ["while (label !== \"😀👍🏽e\u{301}🇺🇸\")"])
        XCTAssertEqual(doHeader.map(\.text), ["do", "while (mark === \"𝔘🎉\");"])
        for segment in whileHeader + doHeader {
            XCTAssertEqual(utf16Text(text, segment.range.utf16Range), segment.text)
        }
        XCTAssertEqual(whileHeader.first?.range.start.utf16Offset, 23)
        XCTAssertEqual(doHeader.last?.range.start.utf16Offset, 97)
    }

    func testLoopHeaderSourceKeepsSegmentsThatSplitGraphemeClusters() {
        // The loop starts after a non-BMP scalar, and its header ends between "e" and its combining accent,
        // inside one Character.
        let text = "😀🎉e\u{301}{}"
        let loop = node("while_statement", 2, 8, in: text, children: [
            node("while", 2, 4, in: text),
            node("condition", 4, 5, in: text),
            node("statement_block", 5, 8, in: text, fieldName: "body")
        ])

        let header = loop.flowLoopHeaderSource(in: LanguageProfile.profile(for: .javascript))

        XCTAssertEqual(header.map(\.text), ["🎉e"])
        XCTAssertEqual(header.first?.range.utf16Range, 2 ..< 5)
    }

    func testTypeScopeCacheKeyUnchanged() {
        let text = "struct Box<Item> {}\nextension Box { func render(_ item: Item) -> String { \"😀 \\(item)\" } }\n"
        let request = TypeScopeInputs.Request(
            snapshot: SourceSnapshot(
                path: "/tmp/Sources/Box.swift", revision: RevisionIdentity("target"), language: .swift, text: text
            ),
            bodies: [StableID(rawValue: "body")]
        )

        let key = TypeScopeCache.Key(request)

        // The CryptoKit SHA-256 of the UTF-8 text, recorded before the cache moved to the portable digest.
        XCTAssertEqual(
            Array(key.digest).map { byte in (byte < 16 ? "0" : "") + String(byte, radix: 16) }.joined(),
            "2809710c1dd89a5e0ed0f67e2e121f9d98c0e6a85aecfcf013be73ff67fe2292"
        )
        XCTAssertEqual(key, TypeScopeCache.Key(request))
        XCTAssertEqual(key.path, "/tmp/Sources/Box.swift")
        XCTAssertEqual(key.language, .swift)
    }

    func testLogPathKeepsTheLastComponentOfAbsolutePaths() {
        let expected = [
            "/a/b/c.swift": "c.swift",
            "/tmp/": "tmp",
            "/": "/",
            "//": "/",
            "/a//b": "b",
            "/a/b//": "b",
            "/a/..": "..",
            "/a/\u{301}b": "\u{301}b",
            "/Ünïcödé/fïlé 🎉.swift": "fïlé 🎉.swift",
            "/a/b?c#d": "b?c#d",
            "Sources/Relative.swift": "Sources/Relative.swift",
            "": ""
        ]
        for (path, name) in expected.sorted(by: { $0.key < $1.key }) {
            XCTAssertEqual(TypeScopeInputs.logPath(path), name, path)
        }
    }

    private func utf16Text(_ text: String, _ range: Range<Int>) -> String {
        String(decoding: Array(text.utf16)[range], as: UTF16.self)
    }

    private func node(
        _ kind: String,
        _ start: Int,
        _ end: Int,
        in text: String,
        fieldName: String? = nil,
        children: [SyntaxNode] = []
    ) -> SyntaxNode {
        SyntaxNode(
            id: StableID(rawValue: "\(kind):\(start)"),
            kind: kind,
            fieldName: fieldName,
            range: SourceRange(start: location(start, in: text), end: location(end, in: text)),
            text: utf16Text(text, start ..< end),
            children: children
        )
    }

    private func location(_ utf16Offset: Int, in text: String) -> SourceLocation {
        let prefix = utf16Text(text, 0 ..< utf16Offset)
        return SourceLocation(
            utf8Offset: prefix.utf8.count, utf16Offset: utf16Offset, line: 0, utf16Column: utf16Offset
        )
    }
}
