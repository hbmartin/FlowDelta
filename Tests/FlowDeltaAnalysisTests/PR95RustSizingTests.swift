@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Whether a Rust associated type is `Sized` after PR #95: the caller's exact bindings past an unknown declaration,
/// trait arguments that name the caller's own generics, the owner of a projection, and the supertraits of a trait in
/// the analysis.
final class PR95RustSizingTests: XCTestCase {
    /// A declaration bound whose trait may or may not be the standard `Clone` leaves the associated type's size
    /// unknown, but the caller's binding or constraint on the same trait instance still decides it: `u8` is `Sized`
    /// and `str` is not, whatever the trait's declaration says.
    func testAnExactCallerBindingDecidesPastAnUnknownDeclarationBound() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use foreign::Clone;
        pub trait Pick { fn pick() -> u8; }
        pub trait Walk { type Stride: ?Sized + Clone; }
        pub struct Wrap<T>(T);
        impl<T: Walk> Wrap<T> where <T as Walk>::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<T: Walk> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl<T: Walk + Walk<Stride = u8>> Wrap<T> { fn bound() -> u8 { Self::pick() } }
        impl<T: Walk + Walk<Stride: Sized>> Wrap<T> { fn constrained() -> u8 { Self::pick() } }
        impl<T: Walk + Walk<Stride = str>> Wrap<T> { fn unsized() -> u8 { Self::pick() } }
        impl<T: Walk> Wrap<T> { fn unknown() -> u8 { Self::pick() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "Wrap.bound", "Wrap.constrained", "Wrap.unsized", "Wrap.unknown"
        ]), [
            "Wrap.bound -> Wrap.pick receiver added",
            "Wrap.constrained -> Wrap.pick receiver added",
            "Wrap.unknown -> ?pick - added",
            "Wrap.unsized -> <Wrap as Pick>.pick receiver added"
        ])
    }
}
