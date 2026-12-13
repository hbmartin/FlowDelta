@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust types and members after PR #70: `impl` owners named through a `use`, and modules named like their items.
final class PR70RustMemberTests: XCTestCase {
    /// An `impl` in another module names its type through the file's `use`, so its methods belong to the type that
    /// the struct's own module declares, and a path in that file reaches them.
    func testAnImplInAnotherModuleKeysItsMethodsUnderTheImportedType() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", """
            mod cart;
            use cart::Cart;
            pub fn checkout(c: &Cart) -> u8 { c.subtotal() }
            """),
            ("src/cart/mod.rs", .rust, "", "mod ops;\npub struct Cart { pub items: u8 }\n"),
            ("src/cart/ops.rs", .rust, "", """
            use super::Cart;
            impl Cart {
                pub fn subtotal(&self) -> u8 { self.items }
                pub fn empty() -> Self { Cart { items: 0 } }
                pub fn again() -> u8 { Cart::empty().items }
            }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["checkout", "Cart.again"]), [
            "Cart.again -> Cart.empty receiver added",
            "checkout -> Cart.subtotal receiver added"
        ])
        let index = MemberIndex(files: report.files)
        let subtotal = try XCTUnwrap(report.entityChanges.compactMap(\.new).first { $0.name == "subtotal" })
        XCTAssertEqual(index.indexedTypePath(of: subtotal, side: .target), ["cart", "Cart"])
        // The `impl` adds no type of its own beside the struct.
        let scope = MemberScope(path: "src/lib.rs", family: .rust, side: .target)
        XCTAssertEqual(index.typePaths(declaring: "subtotal", family: .rust, side: .target), [["cart", "Cart"]])
        XCTAssertEqual(index.resolve(type: "Cart", in: scope), ["cart", "Cart"])
    }

    /// `use parse::parse` binds the function, so `parse::Parser` still names the type in the module `parse`.
    func testATypePathThroughAModuleNamedLikeItsImportedItemResolves() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod parse {
            pub struct Parser;
            impl Parser { pub fn run(&self) {} }
            pub fn parse() {}
        }
        use parse::parse;
        pub fn go(p: parse::Parser) { p.run(); }
        pub fn annotated() { let p: parse::Parser = parse::Parser; p.run(); }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["go", "annotated"]), [
            "annotated -> parse.Parser.run receiver added",
            "go -> parse.Parser.run receiver added"
        ])
        let index = MemberIndex(files: report.files)
        let scope = MemberScope(path: "src/lib.rs", family: .rust, side: .target)
        XCTAssertEqual(index.resolve(type: "parse::Parser", in: scope), ["parse", "Parser"])
    }
}
