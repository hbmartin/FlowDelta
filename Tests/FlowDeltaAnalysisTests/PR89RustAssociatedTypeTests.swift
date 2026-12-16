@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust `Self::` paths after PR #89: whether an associated type, or a type that a configuration gates, is `Sized`
/// through the trait instance, module, block and bounds that declare it.
final class PR89RustAssociatedTypeTests: XCTestCase {
    /// A binding answers only for the trait instance it binds: `Walk<u16, Stride = u8>` says nothing about
    /// `<T as Walk<u8>>::Stride`.
    func testABindingAnswersOnlyForItsTraitsArguments() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Walk<X> { type Stride: ?Sized; }
        pub struct Wrap<T>(T);
        impl<T: Walk<u8>> Wrap<T> where <T as Walk<u8>>::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<T: Walk<u8>> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl<T: Walk<u8> + Walk<u16, Stride = u8>> Wrap<T> { fn other() -> u8 { Self::pick() } }
        impl<T: Walk<u8> + Walk<u8, Stride = u8>> Wrap<T> { fn same() -> u8 { Self::pick() } }
        impl<T: Walk<u8>> Wrap<T> { fn unbound() -> u8 { Self::pick() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.other", "Wrap.same", "Wrap.unbound"]), [
            "Wrap.other -> ?pick - added",
            "Wrap.same -> Wrap.pick receiver added",
            "Wrap.unbound -> <Wrap as Pick>.pick receiver added"
        ])
    }

    /// A required projection names the trait where the function that requires it is written, not where its caller
    /// is, even when the caller's module declares a trait of the same name.
    func testARequiredProjectionNamesTheTraitWhereItIsWritten() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", """
            mod first;
            mod second;
            pub trait Pick { fn pick() -> u8; }
            pub struct Wrap<T>(T);
            pub struct Keep<T>(T);
            """),
            ("src/first.rs", .rust, "", """
            use crate::{Keep, Pick, Wrap};
            pub trait Side { type Item: ?Sized; }
            pub trait Edge { type Item; }
            impl<T: Side> Wrap<T> where <T as Side>::Item: Sized { fn pick() -> u8 { 4 } }
            impl<T: Side> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
            impl<T: Edge> Keep<T> where <T as Edge>::Item: Sized { fn pick() -> u8 { 4 } }
            impl<T: Edge> Pick for Keep<T> { fn pick() -> u8 { 3 } }
            """),
            ("src/second.rs", .rust, "", """
            use crate::{Keep, Pick, Wrap};
            use crate::first::{Edge as OtherEdge, Side as OtherSide};
            pub trait Side { type Item; }
            pub trait Edge { type Item: ?Sized; }
            impl<T: OtherSide> Wrap<T> { fn picker() -> u8 { Self::pick() } }
            impl<T: OtherEdge> Keep<T> { fn keeper() -> u8 { Self::pick() } }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.picker", "Keep.keeper"]), [
            "Keep.keeper -> Keep.pick receiver added",
            "Wrap.picker -> <Wrap as Pick>.pick receiver added"
        ])
    }

    /// `T::Stride` is `<T as Walk>::Stride` when `Walk` is the one trait bound on `T` that declares `Stride`, so a
    /// predicate on either spelling proves the other, and so does the constraint `Walk<Stride: Sized>`.
    func testEquivalentSpellingsOfAProjectionProveItSized() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Walk { type Stride: ?Sized; }
        pub struct Wrap<T>(T);
        impl<T: Walk> Wrap<T> where T::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<T: Walk> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl<T: Walk> Wrap<T> where <T as Walk>::Stride: Sized { fn qualified() -> u8 { Self::pick() } }
        impl<T: Walk> Wrap<T> where T: Walk<Stride: Sized> { fn constrained() -> u8 { Self::pick() } }
        impl<T: Walk> Wrap<T> where T: Walk<Stride: Clone + Send> { fn cloned() -> u8 { Self::pick() } }
        impl<T: Walk> Wrap<T> where T: Walk<Stride: Send> { fn sent() -> u8 { Self::pick() } }
        pub struct Step<T>(T);
        impl<T: Walk> Step<T> where <T as Walk>::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<T: Walk> Pick for Step<T> { fn pick() -> u8 { 3 } }
        impl<T: Walk> Step<T> where T::Stride: Sized { fn shorthand() -> u8 { Self::pick() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "Wrap.qualified", "Wrap.constrained", "Wrap.cloned", "Wrap.sent", "Step.shorthand"
        ]), [
            "Step.shorthand -> Step.pick receiver added",
            "Wrap.cloned -> Wrap.pick receiver added",
            "Wrap.constrained -> Wrap.pick receiver added",
            "Wrap.qualified -> Wrap.pick receiver added",
            "Wrap.sent -> <Wrap as Pick>.pick receiver added"
        ])
    }

    /// In a trait's own function, `Self::Stride` and `<Self as Walk>::Stride` are the same associated type.
    func testATraitsOwnProjectionIsProvedInEitherSpelling() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Walk {
            type Stride: ?Sized;
            fn far() -> u8 where Self::Stride: Sized { 2 }
            fn far_caller() -> u8 where <Self as Walk>::Stride: Sized { Self::far() }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Walk.far_caller"]), [
            "Walk.far_caller -> Walk.far receiver added"
        ])
    }

    /// A trait that a block declares has its own associated types, which say nothing about a trait of the same name
    /// that the module declares, such as one that inherits the name from a supertrait.
    func testABlockTraitSaysNothingAboutTheModulesTrait() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Base { type Item: ?Sized; }
        pub trait Walk: Base {}
        pub trait Step { type Item: ?Sized; }
        pub struct Wrap<T>(T);
        impl<T: Walk> Wrap<T> where <T as Walk>::Item: Sized { fn pick() -> u8 { 4 } }
        impl<T: Walk> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl<T: Walk> Wrap<T> { fn picker() -> u8 { Self::pick() } }
        pub struct Hold<T>(T);
        impl<T: Step> Hold<T> where <T as Step>::Item: Sized { fn pick() -> u8 { 4 } }
        impl<T: Step> Pick for Hold<T> { fn pick() -> u8 { 3 } }
        impl<T: Step> Hold<T> { fn holder() -> u8 { Self::pick() } }
        fn local() {
            trait Walk { type Item; }
            trait Step { type Item; }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.picker", "Hold.holder"]), [
            "Hold.holder -> <Hold as Pick>.pick receiver added",
            "Wrap.picker -> ?pick - added"
        ])
    }

    /// A configuration may leave out an alias, struct or block type, and then its name means another type, such as
    /// the prelude's `String` or the module's `Inner`, so a gated declaration's size is unknown.
    func testAGatedDeclarationHasAnUnknownSize() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn named() -> u8 { 5 } fn gated() -> u8 { 6 } fn plain() -> u8 { 7 } }
        impl<T: Sized> Holder<T> { fn local() -> u8 { 8 } }
        pub trait Named { fn named() -> u8; }
        pub trait Gated { fn gated() -> u8; }
        pub trait Plain { fn plain() -> u8; }
        #[cfg(any())] type String = str;
        #[cfg(feature = "text")] pub struct Text(str);
        pub struct Open(str);
        impl Named for Holder<String> { fn named() -> u8 { 9 } }
        impl Gated for Holder<Text> { fn gated() -> u8 { 9 } }
        impl Plain for Holder<Open> { fn plain() -> u8 { 9 } }
        impl Holder<String> { fn prelude() -> u8 { Self::named() } }
        impl Holder<Text> { fn feature() -> u8 { Self::gated() } }
        impl Holder<Open> { fn ungated() -> u8 { Self::plain() } }
        pub struct Inner(str);
        fn outer() -> u8 {
            #[cfg(any())] struct Inner(u8);
            impl Holder<Inner> { fn block() -> u8 { Self::local() } }
            0
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "Holder<String>.prelude", "Holder<Text>.feature", "Holder<Open>.ungated", "Holder<Inner>.block"
        ]), [
            "Holder<Inner>.block -> ?local - added",
            "Holder<Open>.ungated -> <Holder<Open> as Plain>.plain receiver added",
            "Holder<String>.prelude -> ?named - added",
            "Holder<Text>.feature -> ?gated - added"
        ])
    }

    /// `?Sized` lifts only the implicit bound, so a bound that implies `Sized`, such as `Sized` or `Copy`, still
    /// makes the associated type `Sized`.
    func testABoundThatImpliesSizedOutweighsARelaxedOne() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } }
        pub trait Walk {
            type Both: ?Sized + Sized;
            type Copied: ?Sized + Copy;
            type Made: ?Sized + std::default::Default;
            type Open: ?Sized + Send;
        }
        pub struct Boths<W: Walk>(u8, W::Both);
        pub struct Copies<W: Walk>(u8, W::Copied);
        pub struct Mades<W: Walk>(u8, W::Made);
        pub struct Opens<W: Walk>(u8, W::Open);
        impl<W: Walk> Holder<Boths<W>> { fn both() -> u8 { Self::choose() } }
        impl<W: Walk> Holder<Copies<W>> { fn copied() -> u8 { Self::choose() } }
        impl<W: Walk> Holder<Mades<W>> { fn made() -> u8 { Self::choose() } }
        impl<W: Walk> Holder<Opens<W>> { fn open() -> u8 { Self::choose() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "Holder<Boths<W>>.both", "Holder<Copies<W>>.copied", "Holder<Mades<W>>.made", "Holder<Opens<W>>.open"
        ]), [
            "Holder<Boths<W>>.both -> Holder.choose receiver added",
            "Holder<Copies<W>>.copied -> Holder.choose receiver added",
            "Holder<Mades<W>>.made -> Holder.choose receiver added",
            "Holder<Opens<W>>.open -> ?choose - added"
        ])
    }
}
