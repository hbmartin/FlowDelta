@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
@testable import FlowDeltaParse
import XCTest

/// Rust types and members after PR #70: `impl` owners named through a `use`, modules named like their items, `impl`
/// owners behind a reference or a pointer, and the results of `crate::`, `self::` and `super::` calls.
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

    /// An `impl` for a reference or a pointer extends the type it points to, so a call through a reference reaches
    /// its methods.
    func testAnImplForAReferenceExtendsTheReferencedType() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use std::ops::Add;
        pub struct Vector { x: u8 }
        impl<'a> Add for &'a Vector {
            type Output = Vector;
            fn add(self, other: &Vector) -> Vector { Vector { x: self.x + other.x } }
        }
        pub fn sum(a: &Vector, b: &Vector) -> Vector { a.add(b) }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["sum"]), ["sum -> <Vector as Add>.add receiver added"])
    }

    /// An `impl` names its owner without references, pointers or lifetimes, a generic owner by its type alone and a
    /// specialized or qualified owner as written, keeping the spaces between words, so reformatting never renames it.
    func testImplOwnersKeepTheirSpellingWithoutReferencesOrFormatting() throws {
        let entities = try rustEntities("""
        pub struct Pair<T>(T);
        pub struct Cart;
        pub trait Shape { fn area(&self) -> u8; }
        impl<T> Pair<T> { fn any(&self) {} }
        impl Pair<u8 ,  u16> { fn bytes(&self) {} }
        impl crate::Cart { fn checkout(&self) {} }
        impl crate::Pair<crate::Cart> { fn wrap(&self) {} }
        impl Shape for Box< dyn  Shape > { fn area(&self) -> u8 { 0 } }
        impl<'a> Shape for &'a mut Pair<u8> { fn area(&self) -> u8 { 1 } }
        impl Shape for *const Cart { fn area(&self) -> u8 { 2 } }
        """)

        XCTAssertEqual(entities, [
            "type Pair []",
            "type Cart []",
            "type Shape []",
            "method Shape.area(&self) [Shape] self",
            "method Pair.any(&self) [Pair] self",
            "method Pair<u8,u16>.bytes(&self) [Pair<u8,u16>] self",
            "method Cart.checkout(&self) [crate::Cart] self",
            "method Pair<crate::Cart>.wrap(&self) [crate::Pair<crate::Cart>] self",
            "method <Box<dyn Shape> as Shape>.area(&self) [Box<dyn Shape>] self",
            "method <Pair<u8> as Shape>.area(&self) [Pair<u8>] self",
            "method <Cart as Shape>.area(&self) [Cart] self"
        ])
    }

    /// A `crate::`, `self::` or `super::` call's result is the one its module's function declares, even when another
    /// module declares a function of the same name with another result, chained or bound by `let`. A type that the
    /// path names through a re-export still gives its function's result.
    func testModulePathCallsAreTypedByTheirOwnModulesFunction() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Cart { pub total: u8 }
        pub struct Other { pub total: u8 }
        pub fn make() -> Cart { Cart { total: 0 } }
        pub fn crate_read() -> u8 { crate::make().total }
        pub fn self_read() -> u8 { self::make().total }
        pub fn let_read() -> u8 { let c = crate::make(); c.total }
        pub fn nested_read() -> u8 { crate::inner::make().total }
        mod shop { pub struct Till { pub total: u8 } impl Till { pub fn open() -> Till { Till { total: 2 } } } }
        pub use shop::Till;
        pub fn reexported() -> u8 { crate::Till::open().total }
        mod inner {
            use super::Other;
            pub fn make() -> Other { Other { total: 1 } }
            pub fn super_read() -> u8 { super::make().total }
            pub fn own_read() -> u8 { self::make().total }
            pub fn own_let() -> u8 { let o = self::make(); o.total }
        }
        """)])

        let totals = MemberReferences.references(in: report.files).filter { $0.member == "total" }
        let cart = try changedEntityID("Cart", in: report)
        let other = try changedEntityID("Other", in: report)
        let till = try changedEntityID("Till", in: report)
        let expected = [
            "crate_read": cart, "self_read": cart, "let_read": cart, "nested_read": other,
            "super_read": cart, "own_read": other, "own_let": other, "reexported": till
        ]
        for (reader, definer) in expected {
            let user = try changedEntityID(reader, in: report)
            XCTAssertEqual(totals.filter { $0.user == user }.map(\.definer), [definer], reader)
        }
    }

    /// Each entity of a `src/lib.rs` with the source, as `kind qualifiedName [container] parameters`.
    private func rustEntities(_ source: String) throws -> [String] {
        let snapshot = SourceSnapshot(
            path: "src/lib.rs",
            revision: RevisionIdentity("r"),
            language: .rust,
            text: source
        )
        return try SourceEntityExtractor().entities(in: SourceSyntaxParser().parse(snapshot)).map { entity in
            let container = (entity.containerPath ?? []).joined(separator: ".")
            let parameters = (entity.parameterNames ?? []).joined(separator: ",")
            return "\(entity.kind) \(entity.qualifiedName) [\(container)]\(parameters.isEmpty ? "" : " \(parameters)")"
        }
    }
}
