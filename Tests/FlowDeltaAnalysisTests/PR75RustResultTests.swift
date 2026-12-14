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
}
