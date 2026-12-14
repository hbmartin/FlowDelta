@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

final class PR75RustResultTests: XCTestCase {
    func testAssociatedCallsInMacroTokensKeepTheirQualifiedOwner() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod models {
            pub struct Cart;
            impl Cart { pub fn new() -> Self { Self } pub fn save(&self) {} }
        }
        pub mod decoy {
            pub struct Cart;
            impl Cart { pub fn new() -> Self { Self } pub fn save(&self) {} }
        }
        macro_rules! pass { ($x:expr) => { $x } }
        fn expanded() { pass!(models::Cart::new().save()); }
        fn parsed() { models::Cart::new().save(); }
        """)])
        let edges = callEdges(in: report, from: ["expanded", "parsed"])
        XCTAssertEqual(edges.filter { $0.contains(".save ") }, [
            "expanded -> models.Cart.save receiver added", "parsed -> models.Cart.save receiver added"
        ])
    }

    func testSelfPathInTraitImplKeepsAnInherentMethodsResult() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        struct Item;
        struct Product;
        struct Decoy;
        impl Product { fn save(&self) {} }
        impl Decoy { fn save(&self) {} }
        impl Item { fn helper(&self) -> Product { Product } }
        trait Shop { fn scoped(&self); fn dot(&self); }
        impl Shop for Item {
            fn scoped(&self) { Self::helper(self).save(); }
            fn dot(&self) { self.helper().save(); }
        }
        """)])
        XCTAssertEqual(
            callEdges(in: report.callGraph).filter { $0.hasPrefix("<Item as Shop>.") && $0.contains(".save ") },
            [
                "<Item as Shop>.dot -> Product.save receiver added",
                "<Item as Shop>.scoped -> Product.save receiver added"
            ]
        )
    }

    func testRawTypeParametersDoNotPublishConcreteResultHints() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        struct T;
        struct Actual;
        impl T { fn save(&self) {} }
        impl Actual { fn save(&self) {} }
        fn raw<r#T>(value: T) -> T { value }
        fn plain<T>(value: T) -> T { value }
        fn use_raw(value: Actual) { raw(value).save(); }
        fn use_plain(value: Actual) { plain(value).save(); }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["use_raw", "use_plain"]).filter { $0.contains("save ") }, [
            "use_plain -> ?save - added", "use_raw -> ?save - added"
        ])
    }

    func testAssociatedTypeImplCanBelongToTheCrateThatDeclaresTheTrait() throws {
        let report = try analyzeMembers([
            ("ext/src/lib.rs", .rust, "", "pub struct Cart;"),
            ("app/src/lib.rs", .rust, "", """
            trait Shop { type Item; }
            struct Local;
            impl Local { fn load() {} }
            mod decoy {
                pub trait Shop { type Item; }
                pub struct Other;
                impl Other { pub fn load() {} }
                impl Shop for ext::Cart { type Item = Other; }
            }
            impl Shop for ext::Cart { type Item = Local; }
            fn projected() { <ext::Cart as Shop>::Item::load(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["projected"]), ["projected -> Local.load receiver added"])
    }

    func testProjectionChecksRepeatedTypeParameters() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        struct Pair<A, B>(A, B);
        trait Shop { type Item; }
        struct Repeated;
        struct Different;
        impl Repeated { fn load() {} }
        impl Different { fn load() {} }
        impl<T> Shop for Pair<T, T> { type Item = Repeated; }
        impl Shop for Pair<u8, u16> { type Item = Different; }
        fn equal() { <Pair<u8, u8> as Shop>::Item::load(); }
        fn mixed() { <Pair<u8, u16> as Shop>::Item::load(); }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["equal", "mixed"]), [
            "equal -> Repeated.load receiver added", "mixed -> Different.load receiver added"
        ])
    }

    func testProjectionResolvesNestedAliasesInEachLexicalScope() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Pair<A, B>(A, B);
        pub struct Wrap<T>(T);
        pub struct Item;
        pub struct Other;
        pub struct Same;
        pub struct Different;
        impl Same { pub fn load() {} }
        impl Different { pub fn load() {} }
        pub trait Shop { type Out; }
        pub trait Repeat { type Out; }
        mod declared {
            use super::{Different, Item as Alias, Other, Pair, Repeat, Same, Shop, Wrap};
            impl Shop for Pair<u8, Wrap<Alias>> { type Out = Same; }
            impl Shop for Pair<u8, Wrap<Other>> { type Out = Different; }
            impl<T> Repeat for Pair<T, T> { type Out = Same; }
            impl Repeat for Pair<Wrap<Alias>, Wrap<Other>> { type Out = Different; }
        }
        mod reader {
            use super::{Item, Item as Actual, Other as Alias, Pair, Repeat, Shop, Wrap};
            fn renamed() { <Pair<u8, Wrap<Actual>> as Shop>::Out::load(); }
            fn shadows() { <Pair<u8, Wrap<Alias>> as Shop>::Out::load(); }
            fn repeated() { <Pair<Wrap<Item>, Wrap<Actual>> as Repeat>::Out::load(); }
            fn mixed() { <Pair<Wrap<Item>, Wrap<Alias>> as Repeat>::Out::load(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "reader.mixed", "reader.renamed", "reader.repeated", "reader.shadows"
        ]), [
            "reader.mixed -> Different.load receiver added",
            "reader.renamed -> Same.load receiver added",
            "reader.repeated -> Same.load receiver added",
            "reader.shadows -> Different.load receiver added"
        ])
    }

    func testConcreteProjectionComparesOpaqueGenericArgumentsByScope() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Pair<A, B>(A, B);
        pub struct Holder<T>(T);
        pub struct Product;
        pub struct Left;
        impl Product { pub fn load() {} }
        impl Left { pub fn load() {} }
        pub trait Shop { type Out; }
        impl Shop for Holder<Vec<u8>> { type Out = Product; }
        impl Shop for Pair<u8, Vec<u8>> { type Out = Product; }
        fn pair() { <Pair<u8, Vec<u8>> as Shop>::Out::load(); }
        fn holder() { <Holder<Vec<u8>> as Shop>::Out::load(); }
        fn qualified() { <Holder<std::vec::Vec<u8>> as Shop>::Out::load(); }
        mod left { pub struct Item; }
        mod right { pub struct Item; }
        mod declarations {
            use crate::{Holder, Left, Product, Shop, left::Item};
            impl Shop for Holder<Vec<Item>> { type Out = Left; }
            impl Shop for Holder<Vec<crate::right::Item>> { type Out = Product; }
        }
        mod reader {
            use crate::{Holder, Shop, right::Item};
            use std::vec::Vec as Vector;
            fn shadow() { <Holder<Vector<Item>> as Shop>::Out::load(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["holder", "pair", "qualified", "reader.shadow"]), [
            "holder -> Product.load receiver added",
            "pair -> Product.load receiver added",
            "qualified -> Product.load receiver added",
            "reader.shadow -> Product.load receiver added"
        ])
    }

    func testNestedProjectionKeepsTheDefiningAndSubstitutedArgumentScopes() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Item;
        pub struct Source;
        pub struct Wrap<T>(T);
        pub struct Holder<T>(T);
        pub struct Product;
        impl Product { pub fn load() {} }
        pub trait Make { type Out; }
        impl Make for Source { type Out = Wrap<Item>; }
        pub trait Select { type Out; }
        mod declared {
            use crate::{Holder, Make, Product, Select, Source};
            impl Select for Holder<<Source as Make>::Out> { type Out = Product; }
        }
        pub trait Nest { type Out; }
        impl<T> Nest for Holder<T> { type Out = Wrap<T>; }
        mod reader {
            use crate::{Holder, Item, Nest, Select, Wrap};
            fn flat() { <Holder<Wrap<Item>> as Select>::Out::load(); }
            fn projected() { <Holder<<crate::Source as crate::Make>::Out> as Select>::Out::load(); }
            fn substituted() { <Holder<<Holder<Item> as Nest>::Out> as Select>::Out::load(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["reader.flat", "reader.projected", "reader.substituted"]), [
            "reader.flat -> Product.load receiver added",
            "reader.projected -> Product.load receiver added",
            "reader.substituted -> Product.load receiver added"
        ])
    }
}
