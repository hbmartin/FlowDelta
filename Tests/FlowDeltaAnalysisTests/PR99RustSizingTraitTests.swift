@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Whether a Rust trait bound proves an associated type `Sized` after PR #99: a trait that a configuration may leave
/// out, and a block's own trait of a module trait's name.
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

    /// A block's own trait is the one its bounds name there, not the module's trait of that name, but its
    /// supertraits are not indexed. A constraint with the block's `Fixed`, which has none, or its `Loose: Sized`
    /// leaves the size unknown, where rustc runs the trait's function for the first and the inherent one for the
    /// second. Outside the block, the module's `Fixed: Sized` still proves it.
    func testABlocksOwnTraitBorrowsNothingFromTheModulesNamesake() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Fixed: Sized {}
        pub trait Loose {}
        pub trait Walk { type Stride: ?Sized; }
        pub struct Wrap<T>(T);
        impl<T: Walk> Wrap<T> where <T as Walk>::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<T: Walk> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl<T: Walk + Walk<Stride: Fixed>> Wrap<T> { fn module() -> u8 { Self::pick() } }
        pub fn outer() -> u8 {
            trait Fixed {}
            trait Loose: Sized {}
            impl<T: Walk + Walk<Stride: Fixed>> Wrap<T> { fn fixed() -> u8 { Self::pick() } }
            impl<T: Walk + Walk<Stride: Loose>> Wrap<T> { fn loose() -> u8 { Self::pick() } }
            0
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.module", "Wrap.fixed", "Wrap.loose"]), [
            "Wrap.fixed -> ?pick - added",
            "Wrap.loose -> ?pick - added",
            "Wrap.module -> Wrap.pick receiver added"
        ])
    }
}
