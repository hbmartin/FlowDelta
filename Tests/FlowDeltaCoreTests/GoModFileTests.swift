import FlowDeltaCore
import XCTest

/// `GoModFile.modulePath(in:)` reads a go.mod file's `module` directive as the Go command does
/// (`golang.org/x/mod/modfile`). Each expectation was checked with `go mod edit -json` (Go 1.27.5), or, for a path
/// that go.mod's grammar accepts and the Go command refuses as malformed, such as an empty one, with `go list -m`.
final class GoModFileTests: XCTestCase {
    func testTheModuleLineNamesTheModule() {
        XCTAssertEqual(GoModFile.modulePath(in: "// comment\nmodule example.com/m\n\ngo 1.22\n"), "example.com/m")
        XCTAssertEqual(GoModFile.modulePath(in: "module \"example.com/quoted\"\n"), "example.com/quoted")
        XCTAssertEqual(GoModFile.modulePath(in: "module example.com/crlf\r\n"), "example.com/crlf")
        XCTAssertNil(GoModFile.modulePath(in: "go 1.22\nrequire example.com/x v1.0.0\n"))
        XCTAssertNil(GoModFile.modulePath(in: "module \"\"\n"))
        XCTAssertNil(GoModFile.modulePath(in: ""))
    }

    /// The rows of note 021's table, where the Go command and FlowDelta's earlier reader disagreed.
    func testTheFormsAWordSplitMisreadDeclareTheirModule() {
        XCTAssertEqual(GoModFile.modulePath(in: "module (\nexample.com/m\n)\n"), "example.com/m")
        XCTAssertEqual(GoModFile.modulePath(in: "module(\n\"example.com/m\"\n)\n"), "example.com/m")
        XCTAssertEqual(GoModFile.modulePath(in: "module example.com/m// c\n"), "example.com/m")
        XCTAssertEqual(GoModFile.modulePath(in: "module \"example.com/m\"//c\n"), "example.com/m")
        XCTAssertEqual(GoModFile.modulePath(in: "module \"example.com/m\"\n"), "example.com/m")
    }

    /// The Go command reads go.mod with its own lexer, and these forms all declare a module it accepts.
    func testTheModuleDirectiveIsReadAsGoReadsIt() {
        XCTAssertEqual(GoModFile.modulePath(in: "module (\n\texample.com/block\n)\n"), "example.com/block")
        XCTAssertEqual(
            GoModFile.modulePath(in: "module(\n\t\"example.com/block\" // the module\n)\n"),
            "example.com/block"
        )
        XCTAssertEqual(GoModFile.modulePath(in: "module (\n\n// first\n\texample.com/later\n)\n"), "example.com/later")
        XCTAssertEqual(GoModFile.modulePath(in: "module example.com/m// trailing\n"), "example.com/m")
        XCTAssertEqual(GoModFile.modulePath(in: "module \"example.com/m\"//trailing\n"), "example.com/m")
        XCTAssertEqual(
            GoModFile.modulePath(in: "module \"example.com/\\u006d\\x2f\\\"q\\\"\"\n"),
            "example.com/m/\"q\""
        )
        XCTAssertEqual(
            GoModFile.modulePath(in: "go 1.22 // module example.com/no\nmodule example.com/yes\n"),
            "example.com/yes"
        )
        XCTAssertNil(GoModFile.modulePath(in: "// module example.com/commented\n"))
        XCTAssertNil(GoModFile.modulePath(in: "module (\n)\n"))
        XCTAssertNil(GoModFile.modulePath(in: "module \"example.com/unterminated\n"))
        XCTAssertNil(GoModFile.modulePath(in: "module \"bad\\qescape\"\n"))
        XCTAssertNil(GoModFile.modulePath(in: "module example.com/a example.com/b\n"))
        XCTAssertNil(GoModFile.modulePath(in: "modulex example.com/m\n"))
    }

    /// The Go command refuses these go.mod files, so they declare no module.
    func testAModuleDirectiveGoRefusesDeclaresNoModule() {
        XCTAssertNil(GoModFile.modulePath(in: "module `example.com/raw`\n"), "Go reserves backquotes")
        XCTAssertNil(GoModFile.modulePath(in: "module exa'mple\n"), "Only a double-quoted path may hold a quote")
        XCTAssertNil(GoModFile.modulePath(in: "module\nmodule example.com/late\n"), "A module directive needs a path")
        XCTAssertNil(GoModFile.modulePath(in: "module example.com/m\nmodule example.com/n\n"), "Repeated")
        XCTAssertNil(GoModFile.modulePath(in: "module (\n\texample.com/a\n\texample.com/b\n)\n"), "Repeated in a block")
        XCTAssertNil(GoModFile.modulePath(in: "module /*c*/ x\n"), "go.mod has only // comments")
        XCTAssertNil(GoModFile.modulePath(in: "module (\n\texample.com/m\n"), "An unclosed block")
    }

    /// A double-quoted path is unquoted as Go's `strconv.Unquote` does, and one it cannot unquote declares no module.
    /// Other directives, blocks and punctuation around the module directive are read past.
    func testGoStringEscapesAndOtherDirectivesAreReadAsGoReadsThem() {
        XCTAssertEqual(GoModFile.modulePath(in: #"module "a\101\U0001F600\tb""#), "aA😀\tb")
        XCTAssertNil(GoModFile.modulePath(in: #"module "\777""#), "An octal escape is one byte")
        XCTAssertNil(GoModFile.modulePath(in: #"module "\uD800""#), "A surrogate is not a character")
        XCTAssertNil(GoModFile.modulePath(in: #"module "\x4""#), "A short hex escape")
        XCTAssertNil(GoModFile.modulePath(in: #"module "\'""#), "Go has no \\' in double quotes")
        XCTAssertNil(GoModFile.modulePath(in: "module \"no end"))
        XCTAssertNil(GoModFile.modulePath(in: "module \"trailing\\"))
        XCTAssertNil(GoModFile.modulePath(in: "module \u{7}bell\n"), "Go's lexer refuses an unprintable character")
        XCTAssertEqual(
            GoModFile.modulePath(in: "require (\n\tmodule v1.0.0\n)\nmodule example.com/m\nretract [v1.0.0, v1.0.5]\n"),
            "example.com/m"
        )
    }

    func testEveryEscapeDecodesAsGoDecodesIt() {
        XCTAssertEqual(GoModFile.modulePath(in: #"module "\a\b\f\n\r\t\v\\\"""#), "\u{7}\u{8}\u{C}\n\r\t\u{B}\\\"")
        XCTAssertEqual(GoModFile.modulePath(in: #"module "\x41\101é\U000000E9\xc3\xa9""#), "AAééé")
        XCTAssertEqual(GoModFile.modulePath(in: #"module "é""#), "é", "Hex digits in either case")
        XCTAssertNil(GoModFile.modulePath(in: #"module "\x+1""#), "Only hex digits, without a sign")
        XCTAssertNil(GoModFile.modulePath(in: #"module "\18""#), "8 is not an octal digit")
        XCTAssertNil(GoModFile.modulePath(in: #"module "\xff""#), "A module path is UTF-8")
        XCTAssertNil(GoModFile.modulePath(in: #"module "\U00110000""#), "Past the last character")
        XCTAssertNil(GoModFile.modulePath(in: #"module "\u12""#), "A short character escape")
        XCTAssertNil(GoModFile.modulePath(in: "module \"a\\\nb\"\n"), "A string ends on its line, even after \\")
    }

    /// Go's lexer refuses a character that is not printable, or a space other than a space, tab, carriage return or
    /// newline, anywhere outside comments and strings.
    func testWordsHoldOnlyWhatGoCountsAsPrintable() {
        XCTAssertEqual(GoModFile.modulePath(in: "module example.com/a;b+ü\n"), "example.com/a;b+ü")
        XCTAssertEqual(
            GoModFile.modulePath(in: "module \"example.com/\u{200B}\"\n// \u{7}\u{A0}\n"),
            "example.com/\u{200B}"
        )
        XCTAssertNil(GoModFile.modulePath(in: "module\u{A0}example.com/m\n"), "A no-break space")
        XCTAssertNil(GoModFile.modulePath(in: "module example.com/\u{200B}m\n"), "A zero width space")
        XCTAssertNil(GoModFile.modulePath(in: "\u{FEFF}module example.com/m\n"), "A byte order mark")
        XCTAssertNil(GoModFile.modulePath(in: "module\u{B}example.com/m\n"), "A vertical tab")
        XCTAssertNil(GoModFile.modulePath(in: "module example.com/m\ngo 1.22\u{C}\n"), "Anywhere in the file")
    }

    /// A line that ends with `(` opens a block, `( )` at a line's end is an empty one, and a parenthesis anywhere
    /// else is an argument.
    func testBlocksOpenOnlyAtTheEndOfALine() {
        XCTAssertEqual(GoModFile.modulePath(in: "module ( // the module\n\texample.com/m\n)// end\n"), "example.com/m")
        XCTAssertEqual(GoModFile.modulePath(in: "module ()\nmodule example.com/x\n"), "example.com/x")
        XCTAssertEqual(GoModFile.modulePath(in: "module ( )\nmodule example.com/x\n"), "example.com/x")
        XCTAssertEqual(
            GoModFile.modulePath(in: "module example.com/m\nrequire (\n\tex.com/a v1\n) // c\n"),
            "example.com/m"
        )
        XCTAssertNil(GoModFile.modulePath(in: "module (example.com/m\n)\n"), "Not a block, so two arguments")
        XCTAssertNil(GoModFile.modulePath(in: "module ( ) x\n"))
        XCTAssertNil(GoModFile.modulePath(in: "module [\n"), "Punctuation is not a path")
        XCTAssertNil(GoModFile.modulePath(in: "module x (\n)\n"), "A block's verb stands alone")
        XCTAssertNil(GoModFile.modulePath(in: "module x ( )\nmodule example.com/y\n"), "A block's verb stands alone")
        XCTAssertNil(GoModFile.modulePath(in: "module (\nexample.com/m\n) junk\n"), "Text after the closing `)`")
        XCTAssertNil(GoModFile.modulePath(in: "module example.com/m\nrequire (\n"), "Any unclosed block")
    }
}
