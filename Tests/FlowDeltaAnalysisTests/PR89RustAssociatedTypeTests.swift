@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust `Self::` paths after PR #89: whether an associated type, or a type that a configuration gates, is `Sized`
/// through the trait instance, module, block and bounds that declare it.
final class PR89RustAssociatedTypeTests: XCTestCase {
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
}
