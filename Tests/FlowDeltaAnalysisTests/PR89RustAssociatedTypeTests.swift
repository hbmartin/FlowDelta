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
}
