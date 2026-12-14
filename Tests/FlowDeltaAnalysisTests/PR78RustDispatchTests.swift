@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust method dispatch after PR #78: the form a `Self` value takes, inherent items first for `Self::` paths, and
/// receivers whose form is unknown or whose method takes `self` through another type.
final class PR78RustDispatchTests: XCTestCase {
    /// A value that `Self::default()` builds is the impl's own type, whatever form `self` takes in the caller; `self`
    /// itself, bare or in parentheses, keeps the caller's form.
    func testASelfValueTakesTheImplOwnersFormAndSelfTakesTheCallers() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        #[derive(Default)]
        pub struct Set;
        pub trait Tr { fn consume(self); }
        pub trait Tr2 { fn consume(self); }
        impl Tr for Set { fn consume(self) {} }
        impl Tr2 for &Set { fn consume(self) {} }
        impl Set {
            pub fn fresh(&self) { Self::default().consume() }
            pub fn mine(&self) { self.consume() }
            pub fn wrapped(&self) { (self).consume() }
        }
        """)])

        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.hasPrefix("Set.") && $0.contains("consume") }, [
            "Set.fresh -> <Set as Tr>.consume receiver added",
            "Set.mine -> <&Set as Tr2>.consume receiver added",
            "Set.wrapped -> <&Set as Tr2>.consume receiver added"
        ])
    }

    /// `Self::helper()` in a trait impl names the type's inherent function before the trait's, as the result that
    /// the call gives its receiver already does; without an inherent one it names the impl's own.
    func testASelfPathTakesTheInherentFunctionBeforeTheTraits() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        struct Item;
        struct Other;
        struct Product;
        struct Decoy;
        impl Product { fn save(&self) {} }
        impl Decoy { fn save(&self) {} }
        impl Item { fn helper() -> Product { Product } }
        trait Shop { fn helper() -> Decoy; fn run(&self); }
        impl Shop for Item {
            fn helper() -> Decoy { Decoy }
            fn run(&self) { Self::helper().save(); }
        }
        impl Shop for Other {
            fn helper() -> Decoy { Decoy }
            fn run(&self) { Self::helper().save(); }
        }
        """)])

        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(".run -> ") }, [
            "<Item as Shop>.run -> Item.helper receiver added",
            "<Item as Shop>.run -> Product.save receiver added",
            "<Other as Shop>.run -> <Other as Shop>.helper receiver added",
            "<Other as Shop>.run -> Decoy.save receiver added"
        ])
    }

    /// A verified Pin receiver reaches a pinned method. Ordinary borrows and unknown receiver forms do not
    /// acquire a definite pinned target.
    func testAPinnedReceiverIsNeverReachedByBorrowing() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use std::pin::Pin;
        pub struct Fut;
        impl Fut { pub fn tick(&self) {} pub fn take(&self) {} pub fn spin(&self) {} }
        pub trait Helper { fn tick(&self); }
        impl Helper for Fut { fn tick(&self) {} }
        pub trait Pinned { fn take(self: Pin<&mut Self>); }
        impl Pinned for Fut { fn take(self: Pin<&mut Self>) {} }
        pub trait Boxed { fn spin(self: Box<Self>); }
        impl Boxed for Fut { fn spin(self: Box<Self>) {} }
        pub struct Lone;
        pub trait Poll { fn poll_it(self: Pin<&mut Self>); }
        impl Poll for Lone { fn poll_it(self: Pin<&mut Self>) {} }
        pub struct Wrapper(Fut);
        pub fn by_ref(f: &Fut) { f.take(); }
        pub fn unbound(Wrapper(fut): Wrapper) { fut.tick(); }
        pub fn boxed(f: Box<Fut>) { f.spin(); }
        pub fn unbound_pin(Wrapper(fut): Wrapper) { fut.take(); }
        pub fn plain(l: &mut Lone) { l.poll_it(); }
        pub fn only_pinned(l: Pin<&mut Lone>) { l.poll_it(); }
        """)])

        XCTAssertEqual(
            callEdges(in: report, from: ["by_ref", "unbound", "boxed", "unbound_pin", "only_pinned", "plain"]),
            [
                "boxed -> ?spin - added",
                "by_ref -> Fut.take receiver added",
                "only_pinned -> <Lone as Poll>.poll_it receiver added",
                "plain -> ?poll_it - added",
                "unbound -> Fut.tick receiver added",
                "unbound_pin -> ?take - added"
            ]
        )
    }

    /// A `self` with a written type is the method's own receiver rather than a parameter of no known type.
    func testAnExplicitlyTypedSelfIsTheMethodsReceiver() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use std::pin::Pin;
        pub struct Fut;
        impl Fut {
            pub fn ping(&self) {}
            pub fn typed(self: &Self) { self.ping(); }
            pub fn pinned(self: Pin<&mut Self>) { self.ping(); }
            pub fn boxed(self: Box<Self>) { self.ping(); }
        }
        pub struct Decoy;
        impl Decoy { pub fn ping(&self) {} }
        """)])

        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.hasPrefix("Fut.") }, [
            "Fut.boxed -> Fut.ping receiver added",
            "Fut.pinned -> Fut.ping receiver added",
            "Fut.typed -> Fut.ping receiver added"
        ])
    }

    /// An unknown form cannot distinguish the value and reference impls. An annotated reference still can.
    func testAnUnknownReceiverFormKeepsCompetingImplsUnresolved() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Set<T>(Vec<T>);
        impl<T> IntoIterator for Set<T> {
            type Item = T;
            type IntoIter = std::vec::IntoIter<T>;
            fn into_iter(self) -> Self::IntoIter { todo!() }
        }
        impl<'a, T> IntoIterator for &'a Set<T> {
            type Item = &'a T;
            type IntoIter = std::slice::Iter<'a, T>;
            fn into_iter(self) -> Self::IntoIter { todo!() }
        }
        pub struct Pair<T>(T);
        pub trait Render { fn render_pick(self); }
        impl<T> Render for &Pair<T> { fn render_pick(self) {} }
        pub trait Deep { fn deep_pick(self); }
        impl<T> Deep for &&Pair<T> { fn deep_pick(self) {} }
        pub struct Holder<'a>(&'a Set<u8>, Pair<u8>);
        pub fn unknown(Holder(set, _): Holder<'_>) { set.into_iter(); }
        pub fn shared(s: &Set<u8>) { s.into_iter(); }
        pub fn pair_only(Holder(_, pair): Holder<'_>) { pair.render_pick(); }
        pub fn deep(pair: &&Pair<u8>) { pair.deep_pick(); }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["unknown", "shared", "pair_only", "deep"]), [
            "deep -> <&&Pair as Deep>.deep_pick receiver added",
            "pair_only -> <&Pair as Render>.render_pick receiver added",
            "shared -> <&Set as IntoIterator>.into_iter receiver added",
            "unknown -> ?into_iter - added"
        ])
    }

    func testSelfDoesNotSelectAnotherCratesInherentMethod() throws {
        let report = try analyzeMembers([
            ("one/src/lib.rs", .rust, "", """
            pub struct Item;
            pub trait Factory { fn run(); fn helper(); }
            impl Factory for Item {
                fn run() { Self::helper(); }
                fn helper() {}
            }
            """),
            ("two/src/lib.rs", .rust, "", """
            pub struct Item;
            impl Item { pub fn helper() {} }
            """)
        ])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(".run -> ") }, [
            "<Item as Factory>.run -> <Item as Factory>.helper receiver added"
        ])
    }

    func testSelfRequiresAnInherentImplsBoundsForBothTargetAndResult() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Marker {}
        pub struct Item<T>(T);
        pub struct Product;
        pub struct Decoy;
        impl Product { fn save(&self) {} }
        impl Decoy { fn save(&self) {} }
        impl<T: Marker> Item<T> { fn helper() -> Product { Product } }
        trait Factory { fn run(); fn helper() -> Decoy; }
        impl<T> Factory for Item<T> {
            fn run() { Self::helper().save(); }
            fn helper() -> Decoy { Decoy }
        }
        trait Checked { fn run_checked(); }
        impl<U> Checked for Item<U> where U: Marker {
            fn run_checked() { Self::helper().save(); }
        }
        """)])
        let edges = callEdges(in: report.callGraph)
        XCTAssertTrue(edges.contains { $0.contains(".run_checked -> ") && $0.contains("Product.save") })
        XCTAssertTrue(edges.contains { $0.contains(".run_checked -> ") && $0.contains("Item.helper") })
        XCTAssertFalse(edges
            .contains { $0.contains(".run -> ") && ($0.contains("Product.save") || $0.contains("Item.helper")) })
    }

    func testLocalPinAliasDoesNotExcludeAnOrdinaryReceiver() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        type Pin<T> = T;
        struct Thing;
        impl Thing { fn take(&self) {} }
        trait Owned { fn take(self: Pin<Self>); }
        impl Owned for Thing { fn take(self: Pin<Self>) {} }
        fn run() { Thing.take(); }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), ["run -> ?take - added"])
    }

    /// A mutable reference with a named lifetime is a mutable reference, as a parameter and as `self`. PR #76
    /// fixed this; the test pins it.
    func testAMutableReferenceWithANamedLifetimeStaysMutable() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Thing;
        pub trait Shared { fn lock(self); }
        pub trait Mutable { fn lock(self); }
        impl Shared for &Thing { fn lock(self) {} }
        impl Mutable for &mut Thing { fn lock(self) {} }
        pub fn param<'a>(x: &'a mut Thing) { x.lock(); }
        impl Thing { pub fn m<'a>(&'a mut self) { self.lock(); } }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["param", "Thing.m"]), [
            "Thing.m -> <&mut Thing as Mutable>.lock receiver added",
            "param -> <&mut Thing as Mutable>.lock receiver added"
        ])
    }
}
