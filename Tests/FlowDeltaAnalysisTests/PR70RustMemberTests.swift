@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
@testable import FlowDeltaParse
import XCTest

/// Rust types and members after PR #70: `impl` owners named through a `use`, modules named like their items, `impl`
/// owners behind a reference or a pointer, the results of `crate::`, `self::` and `super::` calls, and a binary's
/// view of its package's library.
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
            pub fn parse() {}
        }
        use parse::parse;
        impl parse::Parser { pub fn run(&self) {} }
        pub fn go(p: parse::Parser) { p.run(); }
        pub fn annotated() { let p: parse::Parser = parse::Parser; p.run(); }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["go", "annotated"]), [
            "annotated -> Parser.run receiver added",
            "go -> Parser.run receiver added"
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

        XCTAssertEqual(callEdges(in: report, from: ["sum"]), ["sum -> <&'a Vector as Add>.add receiver added"])
    }

    /// An impl's identity includes indirection and specialization, with canonical spacing between type tokens.
    func testImplOwnersKeepTheirSpellingAcrossFormatting() throws {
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
            "method <&'a mut Pair<u8> as Shape>.area(&self) [&'a mut Pair<u8>] self",
            "method <*const Cart as Shape>.area(&self) [*const Cart] self"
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

    /// A binary names its package's library by the package's name, so the library's types and their methods reach
    /// it, while its own items still come first: its own `helper` and its own `Cart` beat the library's. A head that
    /// names no crate, as `tcp` here, never falls back to the library, whose name is known.
    func testABinaryReachesItsPackageLibraryByThePackageName() throws {
        let report = try analyzeMembers([
            ("mypkg/src/lib.rs", .rust, "", Self.packageLibrary),
            ("mypkg/src/main.rs", .rust, "", """
            use mypkg::App;
            use tcp::connect;
            pub struct Cart { pub count: u8 }
            impl Cart { pub fn total(&self) -> u8 { self.count } }
            fn helper() {}
            fn tally(c: &Cart) -> u8 { c.total() + c.count }
            fn main() { let app = App::new(); app.launch(); helper(); connect(); }
            """)
        ])

        XCTAssertEqual(calls(in: report, from: ["main", "tally"]), [
            "main -> ?connect -",
            "main -> App.launch receiver mypkg/src/lib.rs",
            "main -> App.new receiver mypkg/src/lib.rs",
            "main -> helper direct mypkg/src/main.rs",
            "tally -> Cart.total receiver mypkg/src/main.rs"
        ])
        let ownCart = try XCTUnwrap(report.entityChanges.first {
            $0.new?.name == "Cart" && $0.new?.path == "mypkg/src/main.rs"
        }?.entityID)
        let tally = try changedEntityID("tally", in: report)
        let counts = MemberReferences.references(in: report.files).filter { $0.member == "count" && $0.user == tally }
        XCTAssertEqual(counts.map(\.definer), [ownCart])
    }

    /// A snapshot without a package name cannot establish the origin of an unknown import head.
    func testABinaryDoesNotGuessTheNameOfARootPackageLibrary() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", Self.packageLibrary),
            ("src/main.rs", .rust, "", """
            use mypkg::App;
            fn helper() {}
            fn main() { let app = App::new(); app.launch(); helper(); }
            """)
        ])

        XCTAssertEqual(calls(in: report, from: ["main"]), [
            "main -> ?launch -",
            "main -> ?new -",
            "main -> helper direct src/main.rs"
        ])
    }

    /// A binary in `src/bin` and an integration test reach their package's library through the provisional `src`
    /// crate when no `lib.rs` is analyzed.
    func testABinaryReachesItsPackageLibraryWithoutItsRoot() throws {
        let report = try analyzeMembers([
            ("mypkg/src/app.rs", .rust, "", Self.packageLibrary),
            ("mypkg/src/bin/tool.rs", .rust, "", """
            use mypkg::app::App;
            fn run() { let app = App::new(); app.launch(); }
            """),
            ("mypkg/tests/api.rs", .rust, "", """
            use mypkg::app::App;
            fn check() { let app = App::new(); app.launch(); }
            """)
        ])

        XCTAssertEqual(calls(in: report, from: ["run", "check"]), [
            "check -> App.launch receiver mypkg/src/app.rs",
            "check -> App.new receiver mypkg/src/app.rs",
            "run -> App.launch receiver mypkg/src/app.rs",
            "run -> App.new receiver mypkg/src/app.rs"
        ])
    }

    func testExplicitRustReceiversAndConstructorsStayInTheImportedCrate() throws {
        let report = try analyzeMembers([
            ("mypkg/src/lib.rs", .rust, "", """
            pub struct Cart;
            impl Cart { pub fn open() -> Self { Self } pub fn pack_order(&self) {} }
            """),
            ("mypkg/src/main.rs", .rust, "", """
            use mypkg::Cart as LibraryCart;
            struct Cart;
            impl Cart { fn open() -> Self { Self } fn pack_order(&self) {} }
            struct Shell { part: Cart }
            fn via_alias(cart: &LibraryCart) { cart.pack_order(); LibraryCart::open(); }
            fn via_property(cart: &Shell) { cart.part.pack_order(); }
            fn via_hint(flag: bool) {
                let cart = if flag { Cart } else { Cart };
                cart.pack_order();
            }
            """)
        ])
        XCTAssertEqual(calls(in: report, from: ["via_alias", "via_property", "via_hint"]), [
            "via_alias -> Cart.open receiver mypkg/src/lib.rs",
            "via_alias -> Cart.pack_order receiver mypkg/src/lib.rs",
            "via_hint -> Cart.pack_order name mypkg/src/main.rs",
            "via_property -> Cart.pack_order receiver mypkg/src/main.rs"
        ])
    }

    func testCrateQualifiedReturnLookupDoesNotUseTheLibraryFactory() throws {
        let report = try analyzeMembers([
            ("mypkg/src/lib.rs", .rust, "", """
            pub struct LibraryProduct;
            impl LibraryProduct { pub fn run(&self) {} }
            pub fn make() -> LibraryProduct { LibraryProduct }
            """),
            ("mypkg/src/main.rs", .rust, "", """
            struct BinaryProduct;
            impl BinaryProduct { fn run(&self) {} }
            fn make() -> BinaryProduct { BinaryProduct }
            fn direct() { crate::make().run(); }
            fn bound() { let product = crate::make(); product.run(); }
            """)
        ])
        XCTAssertEqual(calls(in: report, from: ["direct", "bound"]), [
            "bound -> BinaryProduct.run receiver mypkg/src/main.rs",
            "bound -> make direct mypkg/src/main.rs",
            "direct -> BinaryProduct.run receiver mypkg/src/main.rs",
            "direct -> make direct mypkg/src/main.rs"
        ])
    }

    func testUnavailableCrateFactoryDoesNotHintALibraryMethod() throws {
        let report = try analyzeMembers([
            ("mypkg/src/lib.rs", .rust, "", """
            pub struct LibraryProduct;
            impl LibraryProduct { pub fn pack_order(&self) {} }
            pub fn make() -> LibraryProduct { LibraryProduct }
            """),
            ("mypkg/src/main.rs", .rust, "", """
            mod factory;
            pub use factory::make;
            fn bound() { let product = crate::make(); product.pack_order(); }
            """)
        ])
        XCTAssertEqual(calls(in: report, from: ["bound"]), ["bound -> ?make -", "bound -> ?pack_order -"])
    }

    func testReferenceTraitImplementationsKeepSeparateQualifiedCallTargets() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        struct Vector;
        trait Render { fn run(&self); }
        impl Render for Vector { fn run(&self) {} }
        impl Render for &Vector { fn run(&self) {} }
        fn display(value: Vector, reference: &Vector) {
            <Vector as Render>::run(&value);
            <&Vector as Render>::run(&reference);
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["display"]), [
            "display -> <&Vector as Render>.run receiver added",
            "display -> <Vector as Render>.run receiver added"
        ])
    }

    func testImplOwnerSpellingKeepsLiteralsComparisonsAndProjections() throws {
        let entities = try rustEntities("""
        struct Count<const N: usize>;
        struct Flag<const B: bool>;
        trait Assoc { type Value; }
        trait Decorate { fn decorate(&self); }
        struct A;
        impl Assoc for A { type Value = u8; }
        struct Wrapper<T>(T);
        const ENABLED: bool = true;
        impl Count<{ " a ".len() }> { fn spaced(&self) {} }
        impl Count<{ "a".len() }> { fn compact(&self) {} }
        impl Flag<{ 1 > 0 && crate::ENABLED }> { fn flag(&self) {} }
        impl Decorate for Wrapper<<A as Assoc>::Value> { fn decorate(&self) {} }
        """)
        XCTAssertTrue(entities.contains { $0.contains(#"Count<{" a ".len()}>.spaced"#) }, "\(entities)")
        XCTAssertTrue(entities.contains { $0.contains(#"Count<{"a".len()}>.compact"#) }, "\(entities)")
        XCTAssertTrue(entities.contains { $0.contains("Flag<{1>0&&crate::ENABLED}>.flag") }, "\(entities)")
        XCTAssertTrue(entities.contains { $0.contains("[Wrapper<<A as Assoc>::Value>]") }, "\(entities)")
    }

    func testReferenceGenericImplResolvesBothCallForms() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        struct Pair<T>(T);
        trait Render { fn render_pick(self); }
        impl<T> Render for &Pair<T> { fn render_pick(self) {} }
        fn dot(pair: &Pair<u8>) { pair.render_pick(); }
        fn qualified(pair: &Pair<u8>) { <&Pair<u8> as Render>::render_pick(pair); }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["dot", "qualified"]), [
            "dot -> <&Pair as Render>.render_pick receiver added",
            "qualified -> <&Pair as Render>.render_pick receiver added"
        ])
    }

    func testReferencePathsKeepAbsoluteCrateNamesThroughWrappers() throws {
        let dep = "crates/dep/src/lib.rs"
        let app = "crates/app/src/lib.rs"
        let report = try analyzeMembers([
            (dep, .rust, "", """
            pub struct T;
            pub trait Picker { fn pick_value(); }
            impl Picker for T { fn pick_value() {} }
            impl Picker for &T { fn pick_value() {} }
            """),
            (app, .rust, "", """
            mod dep {
                pub struct T;
                impl ::dep::Picker for &T { fn pick_value() {} }
            }
            fn relative() { <&dep::T as ::dep::Picker>::pick_value(); }
            fn absolute() { <&::dep::T as ::dep::Picker>::pick_value(); }
            fn plain() { <::dep::T as ::dep::Picker>::pick_value(); }
            """),
            ("crates/other/src/lib.rs", .rust, "", """
            fn relative_external() { <&dep::T as dep::Picker>::pick_value(); }
            """)
        ])
        XCTAssertEqual(calls(in: report, from: ["relative", "absolute", "plain", "relative_external"]), [
            "absolute -> <&T as Picker>.pick_value receiver \(dep)",
            "plain -> <T as Picker>.pick_value receiver \(dep)",
            "relative -> dep.<&T as ::dep::Picker>.pick_value receiver \(app)",
            "relative_external -> <&T as Picker>.pick_value receiver \(dep)"
        ])
    }

    func testFactoriesResolveTheirOwnResultTypesDespiteCallerShadows() throws {
        let dep = "crates/dep/src/lib.rs"
        let app = "crates/app/src/lib.rs"
        let other = "crates/other/src/lib.rs"
        let report = try analyzeMembers([
            (dep, .rust, "", """
            pub struct Cart;
            impl Cart { pub fn pack_order(&self) {} }
            pub fn make() -> Cart { Cart }
            pub mod api {
                use crate::Cart as Product;
                pub fn make() -> Product { Product }
            }
            """),
            (app, .rust, "", """
            mod dep {
                pub mod api {
                    pub struct Cart;
                    impl Cart { pub fn pack_order(&self) {} }
                    pub fn make() -> Cart { Cart }
                }
            }
            struct Cart;
            impl Cart { fn pack_order(&self) {} }
            fn relative() { dep::api::make().pack_order(); }
            fn absolute() { ::dep::api::make().pack_order(); }
            fn bound() { let cart = ::dep::api::make(); cart.pack_order(); }
            """),
            (other, .rust, "", """
            struct Cart;
            impl Cart { fn pack_order(&self) {} }
            fn single() { dep::make().pack_order(); }
            fn single_bound() { let cart = dep::make(); cart.pack_order(); }
            fn orphan() { dep::api::make().pack_order(); }
            """),
            ("crates/other/src/dep.rs", .rust, "", "pub struct Orphan;")
        ])
        let callers = ["absolute", "bound", "orphan", "relative", "single", "single_bound"]
        XCTAssertEqual(calls(in: report, from: Set(callers)), [
            "absolute -> Cart.pack_order receiver \(dep)",
            "absolute -> api.make direct \(dep)",
            "bound -> Cart.pack_order receiver \(dep)",
            "bound -> api.make direct \(dep)",
            "orphan -> Cart.pack_order receiver \(dep)",
            "orphan -> api.make direct \(dep)",
            "relative -> dep.api.Cart.pack_order receiver \(app)",
            "relative -> dep.api.make direct \(app)",
            "single -> Cart.pack_order receiver \(dep)",
            "single -> make direct \(dep)",
            "single_bound -> Cart.pack_order receiver \(dep)",
            "single_bound -> make direct \(dep)"
        ])
    }

    private static let packageLibrary = """
    pub struct App { pub name: u8 }
    impl App {
        pub fn new() -> App { App { name: 0 } }
        pub fn launch(&self) {}
    }
    pub struct Cart { pub count: u8 }
    impl Cart { pub fn total(&self) -> u8 { self.count } }
    pub fn helper() {}
    pub fn connect() {}
    """

    /// Each call from the callers whose short names are listed, as `caller -> callee resolution path`, where an
    /// external callee reads as `?name` with no path.
    private func calls(in report: RevisionFlowDeltaReport, from callers: Set<String>) -> [String] {
        guard let graph = report.callGraph else { return [] }
        let nodes = Dictionary(graph.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return graph.edges.compactMap { edge -> String? in
            guard let caller = nodes[edge.caller], let callee = nodes[edge.callee] else { return nil }
            let from = String(caller.name.prefix { $0 != "(" })
            guard callers.contains(from) else { return nil }
            let name = String(callee.name.prefix { $0 != "(" })
            let target = callee.external ? "?\(name) -" : "\(name) \(edge.resolution?.rawValue ?? "-")"
            return "\(from) -> \(target)\(callee.path.map { " " + $0 } ?? "")"
        }.sorted()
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
