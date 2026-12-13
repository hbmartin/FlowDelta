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

    func testCallSyntaxRespectsLanguageSpecificStatementBoundaries() throws {
        let rust = try SCIPCallSyntax(source: """
        fn run() {
            f /* first /* nested */ last */
                ::<fn() -> u8>(x);
        }
        """, path: "lib.rs")
        XCTAssertEqual(rust.sites.values.map(\.name), ["f"])

        let go = try SCIPCallSyntax(source: """
        package example
        func Run() {
            x := Value
            (Other)()
            Call /* comment */ (x)
        }
        """, path: "main.go")
        XCTAssertEqual(go.sites.values.map(\.name).sorted(), ["Call", "Other"])
    }

    func testRustSiteMatchesTheExpandedNameAndOwner() throws {
        let syntax = try SCIPCallSyntax(source: """
        use crate::data::save as persist;
        use crate::data as layer;
        fn run() {
            persist();
            layer::load();
            core::mem::drop(1);
            wrapper!(nested());
        }
        """, path: "src/lib.rs")
        let sites = Dictionary(uniqueKeysWithValues: syntax.sites.values.map { ($0.spelling, $0) })
        let persist = try XCTUnwrap(sites["persist"])
        XCTAssertEqual(persist.name, "save")
        XCTAssertEqual(persist.qualifier, ["data"])
        XCTAssertTrue(try persist.names(XCTUnwrap(SCIPSymbol("rust-analyzer cargo app 1 lib/data/save()."))))
        XCTAssertFalse(try persist.names(XCTUnwrap(SCIPSymbol("rust-analyzer cargo app 1 lib/cache/save()."))))

        let load = try XCTUnwrap(sites["load"])
        XCTAssertTrue(try load.names(XCTUnwrap(SCIPSymbol("rust-analyzer cargo app 1 lib/data/load()."))))

        let drop = try XCTUnwrap(sites["drop"])
        XCTAssertTrue(try drop.names(XCTUnwrap(SCIPSymbol("rust-analyzer cargo core 1 lib/mem/drop()."))))
        XCTAssertFalse(try drop.names(XCTUnwrap(SCIPSymbol("rust-analyzer cargo core 1 lib/ptr/drop()."))))
        XCTAssertTrue(syntax.opaqueRustNames.values.contains("nested"))
        XCTAssertNil(sites["nested"])
    }

    func testRustSiteExpandsAnImportNamedLikeItsModuleOnce() throws {
        let syntax = try SCIPCallSyntax(source: """
        mod parse { pub fn parse() {} pub fn helper() {} }
        pub use parse::parse;
        use second as first;
        use first as second;
        fn run() { parse(); parse::helper(); first::go(); }
        """, path: "src/lib.rs")
        let sites = Dictionary(uniqueKeysWithValues: syntax.sites.values.map { ($0.spelling, $0) })
        let parse = try XCTUnwrap(sites["parse"])
        XCTAssertEqual(parse.name, "parse")
        XCTAssertEqual(parse.qualifier, ["parse"])
        XCTAssertTrue(try parse.names(XCTUnwrap(SCIPSymbol("rust-analyzer cargo app 1 lib/parse/parse()."))))
        let helper = try XCTUnwrap(sites["helper"])
        XCTAssertEqual(helper.name, "helper")
        XCTAssertEqual(helper.qualifier, ["parse"])
        XCTAssertNil(sites["go"], "aliases that name each other")
    }

    func testSameHeadRustAliasRequiresTheFullModuleAndCrate() throws {
        let syntax = try SCIPCallSyntax(source: """
        use ::remote::new_api as remote;
        fn run() { remote::save(); }
        """, path: "src/main.rs")
        let site = try XCTUnwrap(syntax.sites.values.first)
        XCTAssertEqual(site.qualifier, ["remote", "new_api"])
        XCTAssertTrue(try site.names(XCTUnwrap(SCIPSymbol("rust-analyzer cargo remote 1 lib/new_api/save()."))))
        XCTAssertFalse(try site.names(XCTUnwrap(SCIPSymbol("rust-analyzer cargo remote 1 lib/old_api/save()."))))
        XCTAssertFalse(try site.names(XCTUnwrap(SCIPSymbol("rust-analyzer cargo other 1 lib/remote/new_api/save()."))))
    }

    func testGoVersionedImportsRequireTheFullPackagePath() throws {
        let syntax = try SCIPCallSyntax(source: """
        package app
        import "example.org/store/v2"
        func run() { store.Save() }
        """, path: "main.go")
        let site = try XCTUnwrap(syntax.sites.values.first)
        XCTAssertEqual(site.goPackage, "example.org/store/v2")
        XCTAssertTrue(try site.names(XCTUnwrap(SCIPSymbol("scip-go gomod app 1 `example.org/store/v2`/Save()."))))
        XCTAssertFalse(try site.names(XCTUnwrap(SCIPSymbol("scip-go gomod app 1 `example.org/store`/Save()."))))
    }
}
