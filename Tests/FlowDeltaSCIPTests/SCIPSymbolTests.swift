@testable import FlowDeltaSCIP
import XCTest

/// SCIP's symbol syntax, in the forms rust-analyzer and scip-go write.
final class SCIPSymbolTests: XCTestCase {
    func testRustAnalyzerSymbols() throws {
        let method = try XCTUnwrap(SCIPSymbol("rust-analyzer cargo cart 0.1.0 lib/impl#[Cart]add()."))
        XCTAssertEqual(method.scheme, "rust-analyzer")
        XCTAssertEqual(method.package, ["cargo", "cart", "0.1.0"])
        XCTAssertEqual(method.descriptors.map(\.suffix), [.namespace, .type, .typeParameter, .method])
        XCTAssertEqual(method.name, "add")
        XCTAssertTrue(method.isCallable)

        let traitMethod = try XCTUnwrap(SCIPSymbol(
            "rust-analyzer cargo core https://github.com/rust-lang/rust/library/core lib/ops/arith/impl#[u32][`Add<Self>`]add()."
        ))
        XCTAssertEqual(traitMethod.descriptors.map(\.name), ["lib", "ops", "arith", "impl", "u32", "Add<Self>", "add"])

        let field = try XCTUnwrap(SCIPSymbol("rust-analyzer cargo cart 0.1.0 lib/Cart#total."))
        XCTAssertFalse(field.isCallable)
        XCTAssertEqual(field.name, "total")
    }

    func testScipGoSymbols() throws {
        let method = try XCTUnwrap(SCIPSymbol(
            "scip-go gomod example.org/app v1.2.0 `example.org/app/store`/Store#Save(+1)."
        ))
        XCTAssertEqual(method.descriptors, [
            .init(name: "example.org/app/store", suffix: .namespace),
            .init(name: "Store", suffix: .type),
            .init(name: "Save", suffix: .method)
        ])
        XCTAssertTrue(method.isCallable)
    }

    func testEveryDescriptorAndEscape() throws {
        let symbol = try XCTUnwrap(SCIPSymbol("my  scheme . pkg  name . a/b#c.d:e!(p)[T]`odd``name`#f()."))
        XCTAssertEqual(symbol.scheme, "my scheme")
        XCTAssertEqual(symbol.package, [".", "pkg name", "."])
        XCTAssertEqual(symbol.descriptors, [
            .init(name: "a", suffix: .namespace),
            .init(name: "b", suffix: .type),
            .init(name: "c", suffix: .term),
            .init(name: "d", suffix: .meta),
            .init(name: "e", suffix: .macro),
            .init(name: "p", suffix: .parameter),
            .init(name: "T", suffix: .typeParameter),
            .init(name: "odd`name", suffix: .type),
            .init(name: "f", suffix: .method)
        ])
    }

    func testLocalAndMalformedSymbolsAreNotSymbols() {
        for text in [
            "local 3", "", "scheme", "scheme manager name version", "s m n v a", "s m n v a?", "s m n v `a",
            "s m n v (a", "s m n v [a", "s m n v a(b", "s m n v a().x", " m n v a.", "s m n v ``.", "s m n v ."
        ] {
            XCTAssertNil(SCIPSymbol(text), text)
        }
    }
}
