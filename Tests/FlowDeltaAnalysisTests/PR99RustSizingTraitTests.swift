@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Whether a Rust trait bound proves an associated type `Sized` after PR #99: a trait that a configuration may leave
/// out, a block's own trait of a module trait's name, traits whose identity is unknown, and a wide hierarchy of
/// supertraits.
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

    /// A configuration may leave out a trait, and its name then means another trait, such as the prelude's
    /// `Iterator`, whose `Item` is `Sized`. The left-out trait's `?Sized` relaxes nothing, so the size is unknown,
    /// however the projection names the trait.
    func testATraitThatAConfigurationMayLeaveOutDeclaresNoAssociatedType() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        #[cfg(any())]
        pub trait Iterator { type Item: ?Sized; }
        pub struct Wrap<T>(T);
        pub trait Pick { fn named() -> u8; fn bare() -> u8; }
        impl<T: Iterator> Pick for Wrap<T> { fn named() -> u8 { 0 } fn bare() -> u8 { 0 } }
        impl<T: Iterator> Wrap<T> where <T as Iterator>::Item: Sized { fn named() -> u8 { 1 } }
        impl<T: Iterator> Wrap<T> where T::Item: Sized { fn bare() -> u8 { 1 } }
        impl<T: Iterator> Wrap<T> { fn run() -> u8 { Self::named() + Self::bare() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run"]), [
            "Wrap.run -> ?bare - added",
            "Wrap.run -> ?named - added"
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

    /// Traits that a macro declares have no identity the analysis knows, so a binding, a constraint or a predicate
    /// on `Second` says nothing about `First`'s associated type of the same name, which stays unknown.
    func testTraitsOfUnknownIdentityAreNeverTheSame() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        macro_rules! traits {
            () => {
                pub trait First { type Item: ?Sized; }
                pub trait Second { type Item: ?Sized; }
            };
        }
        traits!();
        pub trait Pick { fn pick() -> u8; }
        pub struct Wrap<T>(T);
        impl<T: First> Wrap<T> where <T as First>::Item: Sized { fn pick() -> u8 { 4 } }
        impl<T: First> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl<T: First + Second<Item = u8>> Wrap<T> { fn bound() -> u8 { Self::pick() } }
        impl<T: First + Second<Item: Sized>> Wrap<T> { fn constrained() -> u8 { Self::pick() } }
        impl<T: First + Second> Wrap<T> where <T as Second>::Item: Sized { fn stated() -> u8 { Self::pick() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.bound", "Wrap.constrained", "Wrap.stated"]), [
            "Wrap.bound -> ?pick - added",
            "Wrap.constrained -> ?pick - added",
            "Wrap.stated -> ?pick - added"
        ])
    }

    /// A hierarchy that reaches the same ancestors along many paths answers once for each trait, so a `Sized`
    /// supertrait proves the bound whichever order the supertraits are written in, and a cycle leaves it unknown in
    /// either order.
    func testAWideHierarchyProvesSizedInEitherOrder() throws {
        let levels = 5
        var traits = ["pub trait Root {}", "pub trait Direct: Sized {}"]
        for level in 0 ..< levels {
            let below = level == 0 ? ["Root", "Root"] : ["Left\(level - 1)", "Right\(level - 1)"]
            let bounds = below.joined(separator: " + ")
            traits.append("pub trait Left\(level): \(bounds) {}")
            traits.append("pub trait Right\(level): \(bounds) {}")
        }
        let top = "Left\(levels - 1) + Right\(levels - 1)"
        traits.append("pub trait Diamond: \(top) {}")
        let report = try analyzeMembers([("src/lib.rs", .rust, "", traits.joined(separator: "\n") + """

        pub trait Late: Diamond + Direct {}
        pub trait Early: Direct + Diamond {}
        pub trait Spin: Spun {}
        pub trait Spun: Spin + Diamond {}
        pub trait Before: Spin + Diamond {}
        pub trait After: Diamond + Spin {}
        pub trait Walk {
            type Late: ?Sized + Late;
            type Early: ?Sized + Early;
            type Before: ?Sized + Before;
            type After: ?Sized + After;
        }
        pub struct Wrap<T>(T);
        pub trait Pick { fn late() -> u8; fn early() -> u8; fn before() -> u8; fn after() -> u8; }
        impl<T: Walk> Pick for Wrap<T> {
            fn late() -> u8 { 0 } fn early() -> u8 { 0 } fn before() -> u8 { 0 } fn after() -> u8 { 0 }
        }
        impl<T: Walk> Wrap<T> where <T as Walk>::Late: Sized { fn late() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> where <T as Walk>::Early: Sized { fn early() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> where <T as Walk>::Before: Sized { fn before() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> where <T as Walk>::After: Sized { fn after() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> { fn run() -> u8 { Self::late() + Self::early() + Self::before() + Self::after() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run"]), [
            "Wrap.run -> ?after - added",
            "Wrap.run -> ?before - added",
            "Wrap.run -> Wrap.early receiver added",
            "Wrap.run -> Wrap.late receiver added"
        ])
    }
}
