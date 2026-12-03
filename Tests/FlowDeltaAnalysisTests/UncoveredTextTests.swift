import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaMatch
import FlowDeltaParse
import XCTest

/// A grammar can hide the token that holds some source text, which leaves that text out of every child: the plain
/// characters of a Python string between two escapes, a Python format specifier, or the digits of a Swift `\u{…}`.
/// The structural digests and GumTree must still see it, or an edit there reads as no change at all.
final class UncoveredTextTests: XCTestCase {
    private struct Case {
        let path: String
        let old: String
        let new: String
        let reason: String

        init(_ path: String, _ old: String, _ new: String, _ reason: String) {
            self.path = path
            self.old = old
            self.new = new
            self.reason = reason
        }
    }

    func testAnEditToTextNoChildCoversIsAChange() throws {
        let python = { (value: String) in "def run(v):\n    return \(value)\n" }
        let script = { (value: String) in "function run(v) {\n  return \(value);\n}\n" }
        let typed = { (value: String) in "function run(v: number): string {\n  return \(value);\n}\n" }
        let go = { (value: String) in "package run\n\nfunc run(v int) string {\n\treturn \(value)\n}\n" }
        let swift = { (value: String) in "func run(v: Int) -> String {\n    return \(value)\n}\n" }
        let cases = [
            Case("run.py", python(#""Hello\n""#), python(#""Bye\n""#), "plain text before an escape"),
            Case("run.py", python(#""{{a}} x""#), python(#""{{a}} y""#), "plain text after an escaped brace"),
            Case("run.py", python(#"f"{{a}} x""#), python(#"f"{{a}} y""#), "an f-string's text"),
            Case("run.py", python(#"f"{v:02d}""#), python(#"f"{v:03d}""#), "a format specifier"),
            Case("run.py", python(#"" \t""#), python(#""  \t""#), "whitespace in a string counts"),
            Case("run.js", script(#"'Hello\n'"#), script(#"'Bye\n'"#), "JavaScript"),
            Case("run.ts", typed(#"'Hello\n'"#), typed(#"'Bye\n'"#), "TypeScript"),
            Case("run.go", go(#""Hello\n""#), go(#""Bye\n""#), "Go"),
            Case("run.swift", swift(#""Hello\n""#), swift(#""Bye\n""#), "Swift"),
            Case("run.swift", swift(#""\u{41}""#), swift(#""\u{42}""#), "the digits of a Swift unicode escape"),
            Case("run.swift", swift(##"#"a \#(v) b"#"##), swift(##"#"a \#(v)  b"#"##), "a Swift raw string"),
            Case(
                "run.swift",
                "func run() {\n    #warning(\"a  b\")\n}\n",
                "func run() {\n    #warning(\"a b\")\n}\n",
                "a Swift diagnostic's message"
            )
        ]
        for item in cases {
            XCTAssertEqual(try kinds(item), [.modified], "\(item.path): \(item.reason)")
        }
    }

    func testReformattingTextNoChildCoversIsNoChange() throws {
        let cases = [
            Case(
                "run.py",
                "def run():\n    return (\"a\" \\\n        \"b\")\n",
                "def run():\n    return (\"a\" \"b\")\n",
                "a line continuation between two strings"
            ),
            Case(
                "run.swift",
                "func run(v: Int) -> String {\n    return \"\\(v, default: 0) x\"\n}\n",
                "func run(v: Int) -> String {\n    return \"\\(v,default: 0) x\"\n}\n",
                "spacing in a Swift interpolation"
            ),
            Case(
                "run.swift",
                "func run() throws(E) -> Int {\n    return 1\n}\n",
                "func run() throws (E) -> Int {\n    return 1\n}\n",
                "spacing after a typed throws"
            ),
            Case(
                "run.py",
                "def run(v):\n    return f\"{v:02d} \\n\"\n",
                "def run(v):\n        return f\"{v:02d} \\n\"\n",
                "indentation"
            )
        ]
        for item in cases {
            XCTAssertEqual(try kinds(item), [.unchanged], "\(item.path): \(item.reason)")
        }
    }

    /// tree-sitter-swift hides `;`, so a semicolon is uncovered text. Like whitespace, it only separates.
    func testASemicolonAloneIsNoChange() throws {
        let cases = [
            Case(
                "run.swift",
                "func run() -> Int {\n    let x = 1\n    return x\n}\n",
                "func run() -> Int {\n    let x = 1;\n    return x\n}\n",
                "in a function"
            ),
            Case("run.swift", "class Box {\n    var a = 1\n}\n", "class Box {\n    var a = 1;\n}\n", "in a class body")
        ]
        for item in cases {
            let changes = try kinds(item, named: nil)
            XCTAssertFalse(changes.isEmpty, item.reason)
            XCTAssertEqual(Set(changes), [.unchanged], item.reason)
        }
    }

    /// `f"{v=}"` prints the expression as written, with its `=` and the whitespace around it.
    func testASelfDocumentingExpressionKeepsItsSpelling() throws {
        let python = { (value: String) in "def run(v, a, b):\n    return \(value)\n" }
        let changed = [
            Case("run.py", python(#"f"{v=}""#), python(#"f"{v = }""#), "spaces around the ="),
            Case("run.py", python(#"f"{a+b=}""#), python(#"f"{a + b=}""#), "spaces in the expression"),
            Case("run.py", python(#"f"{v=}""#), python(#"f"{v= }""#), "a space after the ="),
            Case("run.py", python(#"f"{v=!r}""#), python(#"f"{v =!r}""#), "a conversion after the =")
        ]
        for item in changed {
            XCTAssertEqual(try kinds(item), [.modified], item.reason)
        }
        let same = Case("run.py", python(#"f"{a+b}""#), python(#"f"{ a + b }""#), "an expression without =")
        XCTAssertEqual(try kinds(same), [.unchanged], same.reason)
    }

    /// Python and Swift read a line break in a literal as `\n`, however the file ends its lines.
    func testALiteralReadsCRLFAsLF() throws {
        let sources = [
            ("run.py", "def run():\n    \"\"\"Doc\\tline\n    more\"\"\"\n    return 1\n"),
            ("run.swift", "func run() -> String {\n    return \"\"\"\n        a\n        b\n        \"\"\"\n}\n")
        ]
        for (path, text) in sources {
            let crlf = Case(path, text, text.replacingOccurrences(of: "\n", with: "\r\n"), "CRLF")
            XCTAssertEqual(try kinds(crlf), [.unchanged], path)
        }
    }

    /// A leaf can map to an inner node of its kind, as `"Hello"` to `"Bye\n"`; their own text decides the update.
    func testGumTreeComparesALeafWithTheInnerNodeItMapsTo() throws {
        let old = try parse("run.py", "x = \"Hello\"\n")
        let oldContent = try XCTUnwrap(old.firstDescendant(kind: "string_content"))
        XCTAssertTrue(oldContent.children.isEmpty)
        for (text, isUpdated) in [("x = \"Bye\\n\"\n", true), ("x = \"Hello\\n\"\n", false)] {
            let new = try parse("run.py", text)
            let newContent = try XCTUnwrap(new.firstDescendant(kind: "string_content"))
            XCTAssertFalse(newContent.children.isEmpty, text)
            let script = GumTreeMatcher().match(old: old, new: new)
            XCTAssertTrue(script.mappings.contains { $0.oldID == oldContent.id && $0.newID == newContent.id }, text)
            XCTAssertEqual(
                script.operations.contains { $0.kind == .update && $0.oldID == oldContent.id },
                isUpdated,
                text
            )
        }
    }

    func testGumTreeUpdatesANodeWhoseUncoveredTextChanged() throws {
        let old = try parse("run.py", "x = \"Hello\\n\"\n")
        let new = try parse("run.py", "x = \"Bye\\n\"\n")
        let oldContent = try XCTUnwrap(old.firstDescendant(kind: "string_content"))
        let newContent = try XCTUnwrap(new.firstDescendant(kind: "string_content"))
        XCTAssertNotEqual(oldContent.structuralDigest, newContent.structuralDigest)
        XCTAssertNotEqual(old.structuralDigest, new.structuralDigest)

        let script = GumTreeMatcher().match(old: old, new: new)
        XCTAssertTrue(script.mappings.contains { $0.oldID == oldContent.id && $0.newID == newContent.id })
        XCTAssertTrue(
            script.operations.contains { $0.kind == .update && $0.oldID == oldContent.id },
            "\(script.operations)"
        )
        // The escape itself kept its text, so it is mapped and not updated.
        let escape = try XCTUnwrap(oldContent.firstDescendant(kind: "escape_sequence"))
        XCTAssertFalse(script.operations.contains { $0.oldID == escape.id && $0.kind == .update })
    }

    func testTheDigestIndexReadsUncoveredTextAsTheDigestDoes() throws {
        let sources = [
            ("run.py", "x = f\"{{a}} {v:>10} \\t y\" + \\\n    \"z\\n\"\n"),
            (
                "run.swift",
                "func run() throws(E) -> String {\n    return \"\\u{41} \\(v, a: 1)\" + #\"a \\#(v) b\"#\n}\n"
            )
        ]
        for (path, text) in sources {
            let root = try parse(path, text)
            let index = SyntaxDigestIndex(root)
            XCTAssertEqual(index.digests, root.descendants.map(\.structuralDigest), path)
            // Each digest depends only on the tree.
            XCTAssertEqual(try SyntaxDigestIndex(parse(path, text)).digests, index.digests, path)
        }
    }

    // MARK: Support

    private func parse(_ path: String, _ text: String) throws -> SyntaxNode {
        let language = try XCTUnwrap(SourceLanguage(path: path))
        let snapshot = SourceSnapshot(path: path, revision: RevisionIdentity("base"), language: language, text: text)
        let tree = try SourceSyntaxParser().parse(snapshot)
        XCTAssertEqual(tree.errorCount, 0, text)
        return tree.root
    }

    /// The kinds of the changes to the entities named `name`, or to every entity when it is nil.
    private func kinds(_ item: Case, named name: String? = "run") throws -> [EntityChangeKind] {
        let language = try XCTUnwrap(SourceLanguage(path: item.path))
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let comparison = RevisionComparison(base: base, target: target, files: [FileComparison(
            old: SourceSnapshot(path: item.path, revision: base, language: language, text: item.old),
            new: SourceSnapshot(path: item.path, revision: target, language: language, text: item.new)
        )])
        let report = try FlowDeltaAnalyzer().analyze(comparison)
        return report.entityChanges
            .filter { change in name.map { (change.new ?? change.old)?.qualifiedName.hasPrefix($0) == true } ?? true }
            .map(\.kind)
    }
}
