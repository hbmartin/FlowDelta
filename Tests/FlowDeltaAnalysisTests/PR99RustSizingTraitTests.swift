@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Whether a Rust trait bound proves an associated type `Sized` after PR #99: a trait that a configuration may leave
/// out.
final class PR99RustSizingTraitTests: XCTestCase {
    /// A configuration may leave out a trait, and its name then means another trait, such as the prelude's `AsRef`,
    /// which `str` implements. The left-out trait's `Sized` supertrait proves nothing, so the size is unknown.
    func testATraitThatAConfigurationMayLeaveOutProvesNothing() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        #[cfg(any())]
        pub trait AsRef<T: ?Sized>: Sized {}
        #[cfg_attr(feature = "fixed", cfg(all()))]
        pub trait Fixed: Sized {}
        pub trait Chained: Fixed {}
        pub trait Walk {
            type Stride: ?Sized + AsRef<str>;
            type Chained: ?Sized + Chained;
        }
        pub struct Wrap<T>(T);
        pub trait Pick { fn stride() -> u8; fn chained() -> u8; }
        impl<T: Walk> Pick for Wrap<T> { fn stride() -> u8 { 0 } fn chained() -> u8 { 0 } }
        impl<T: Walk> Wrap<T> where <T as Walk>::Stride: Sized { fn stride() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> where <T as Walk>::Chained: Sized { fn chained() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> { fn run() -> u8 { Self::stride() + Self::chained() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run"]), [
            "Wrap.run -> ?chained - added",
            "Wrap.run -> ?stride - added"
        ])
    }
}
