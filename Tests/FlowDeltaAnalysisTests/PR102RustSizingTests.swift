@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Whether a Rust type is `Sized` after PR #102: the identity of a trait that a block declares under a module trait's
/// name, an absolute path whose first segment a generic shares, and a hierarchy of supertraits deeper than the
/// proof reads.
final class PR102RustSizingTests: XCTestCase {
    /// A block's `Has` is not the module's `Has`, although the index records both at the module's path. The binding
    /// on the block's `<Key<T> as Has>::Item` says nothing about the module's projection, so rustc cannot prove the
    /// inherent function's bound and runs the trait's. The analysis does not know the block trait's identity, so it
    /// leaves the call unresolved, where rustc's answer would need the block's trait resolved.
    func testABlocksTraitIsNotTheModulesTraitOfItsName() throws {
        let report = try analyzeMembers([("src/main.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Has { type Item; }
        pub trait Walk { type Stride: ?Sized; }
        pub struct Key<T>(T);
        pub struct Wrap<T>(T);
        impl Has for Key<u8> { type Item = u16; }
        impl Walk for u8 { type Stride = u8; }
        impl Walk for u16 { type Stride = str; }
        impl<T> Wrap<T>
        where
            Key<T>: Has,
            <Key<T> as Has>::Item: Walk,
            <<Key<T> as Has>::Item as Walk>::Stride: Sized,
        {
            fn pick() -> u8 { 4 }
        }
        impl<T> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        pub fn outer() -> u8 {
            trait Has { type Item; }
            impl Has for Key<u8> { type Item = u8; }
            impl<T> Wrap<T>
            where
                Key<T>: crate::Has + Has,
                <Key<T> as crate::Has>::Item: Walk,
                <Key<T> as Has>::Item: Walk<Stride = u8>,
            {
                fn run() -> u8 { Self::pick() }
            }
            Wrap::<u8>::run()
        }
        fn main() { assert_eq!(outer(), 3); }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run"]), ["Wrap.run -> ?pick - added"])
    }

    /// A binding or a constraint on a block's `Walk` says nothing about the module's `Walk`, whose `Stride` the
    /// candidate requires `Sized`, so rustc runs the trait's function. The caller's own generic leaves the module's
    /// relaxed `Stride` unsized. A binding on the module's `Walk`, which the block still names by its path, proves it.
    func testABoundOnABlocksTraitIsNoBoundOnTheModulesTrait() throws {
        let report = try analyzeMembers([("src/main.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Walk { type Stride: ?Sized; }
        pub struct Wrap<T>(T);
        impl<T: Walk> Wrap<T> where <T as Walk>::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<T: Walk> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        pub fn outer() -> u8 {
            trait Walk { type Stride: ?Sized; }
            impl<T: crate::Walk + Walk<Stride = u8>> Wrap<T> { fn bound() -> u8 { Self::pick() } }
            impl<T: crate::Walk + Walk<Stride: Sized>> Wrap<T> { fn constrained() -> u8 { Self::pick() } }
            impl<T: crate::Walk + crate::Walk<Stride = u8>> Wrap<T> { fn module() -> u8 { Self::pick() } }
            0
        }
        fn main() {}
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.bound", "Wrap.constrained", "Wrap.module"]), [
            "Wrap.bound -> <Wrap as Pick>.pick receiver added",
            "Wrap.constrained -> <Wrap as Pick>.pick receiver added",
            "Wrap.module -> Wrap.pick receiver added"
        ])
    }

    /// Two blocks' traits named `Has` are two traits, although the index records both at the module's path. The
    /// caller's binding on its own block's `Has` meets neither bound of the candidate, which names the other block's
    /// `Has`, so rustc runs the trait's function. The analysis does not know either block trait's identity, so it
    /// leaves the call unresolved, where rustc's answer would need the blocks' traits resolved.
    func testTwoBlocksTraitsOfOneNameAreNotTheSame() throws {
        let report = try analyzeMembers([("src/main.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub struct Wrap<T>(T);
        impl<T> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        pub fn first() -> u8 {
            trait Has { type Item: ?Sized; }
            impl<T: Has> Wrap<T> where <T as Has>::Item: Sized { fn pick() -> u8 { 4 } }
            0
        }
        pub fn second() -> u8 {
            trait Has { type Item: ?Sized; }
            impl<T: Has<Item = u8>> Wrap<T> { fn run() -> u8 { Self::pick() } }
            impl<T: Has + Has<Item: Sized>> Wrap<T> { fn constrained() -> u8 { Self::pick() } }
            0
        }
        fn main() {}
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run", "Wrap.constrained"]), [
            "Wrap.constrained -> ?pick - added",
            "Wrap.run -> ?pick - added"
        ])
    }

    /// The module's `Has` is the same trait wherever its name is read, in the module or in a block that binds no
    /// other `Has`, even where another block declares a `Has` of its own. The caller's binding on its projection then
    /// proves the candidate's bound, and rustc runs the inherent function.
    func testTheModulesTraitIsTheSameWhereverItsNameIsRead() throws {
        let report = try analyzeMembers([("src/main.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Has { type Item; }
        pub trait Walk { type Stride: ?Sized; }
        pub struct Key<T>(T);
        pub struct Wrap<T>(T);
        impl<T> Wrap<T>
        where
            Key<T>: Has,
            <Key<T> as Has>::Item: Walk,
            <<Key<T> as Has>::Item as Walk>::Stride: Sized,
        {
            fn pick() -> u8 { 4 }
        }
        impl<T> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl<T> Wrap<T> where Key<T>: Has, <Key<T> as Has>::Item: Walk + Walk<Stride = u8> {
            fn module() -> u8 { Self::pick() }
        }
        pub fn outer() -> u8 {
            impl<T> Wrap<T> where Key<T>: crate::Has, <Key<T> as Has>::Item: Walk + Walk<Stride = u8> {
                fn block() -> u8 { Self::pick() }
            }
            0
        }
        pub fn other() -> u8 {
            trait Has { type Item; }
            0
        }
        fn main() {}
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.module", "Wrap.block"]), [
            "Wrap.block -> Wrap.pick receiver added",
            "Wrap.module -> Wrap.pick receiver added"
        ])
    }

    /// `::std::vec::Vec<std>` starts at the crate `std` whatever generic is named `std`, so the generic does not
    /// make the type's size unknown. A `Vec` is `Sized`, so rustc runs the inherent function, as it does where the
    /// generic has another name.
    func testAnAbsolutePathIsNotRootedInAGenericOfItsFirstSegmentsName() throws {
        let report = try analyzeMembers([("src/main.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub struct Wrap<T: ?Sized>(Box<T>);
        impl<T: ?Sized> Wrap<T> where T: Sized { fn pick() -> u8 { 4 } }
        impl<T: ?Sized> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl<std> Wrap<::std::vec::Vec<std>> { fn run() -> u8 { Self::pick() } }
        pub struct Pair<T: ?Sized>(Box<T>);
        impl<T: ?Sized> Pair<T> where T: Sized { fn pick() -> u8 { 4 } }
        impl<T: ?Sized> Pick for Pair<T> { fn pick() -> u8 { 3 } }
        impl<Element> Pair<::std::vec::Vec<Element>> { fn run() -> u8 { Self::pick() } }
        fn main() { assert_eq!(Wrap::<Vec<u8>>::run(), 4); }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "Wrap<::std::vec::Vec<std>>.run", "Pair<::std::vec::Vec<Element>>.run"
        ]), [
            "Pair<::std::vec::Vec<Element>>.run -> Pair.pick receiver added",
            "Wrap<::std::vec::Vec<std>>.run -> Wrap.pick receiver added"
        ])
    }

    /// A shared diamond reaches a chain of supertraits deeper than the proof reads along many paths. Where the depth
    /// limit stops it, the unknown answer holds wherever no more depth remains, so the proof reads each trait once
    /// for each depth at most and still reaches `Direct: Sized` after `Diamond`. rustc proves the bound whichever
    /// order the supertraits are written in.
    func testADeepSharedHierarchyProvesSizedInEitherOrder() throws {
        var traits = ["pub trait Root {}", "pub trait Link0: Root {}"]
        traits += (1 ..< 56).map { "pub trait Link\($0): Link\($0 - 1) {}" }
        traits += ["pub trait Left0: Link55 {}", "pub trait Right0: Link55 {}"]
        for level in 1 ... 10 {
            let bounds = "Left\(level - 1) + Right\(level - 1)"
            traits += ["pub trait Left\(level): \(bounds) {}", "pub trait Right\(level): \(bounds) {}"]
        }
        let report = try analyzeMembers([("src/main.rs", .rust, "", traits.joined(separator: "\n") + """

        pub trait Diamond: Left10 + Right10 {}
        pub trait Direct: Sized {}
        pub trait Late: Diamond + Direct {}
        pub trait Early: Direct + Diamond {}
        \(Self.walkBothOrders)
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run"]), [
            "Wrap.run -> Wrap.early receiver added",
            "Wrap.run -> Wrap.late receiver added"
        ])
    }

    /// Each step of a staircase reaches a chain deeper than the proof reads, one level shallower than the step below
    /// it, so the proof reads the chain again at each depth, far more traits than the work cap. In an acyclic
    /// hierarchy that bounds nothing, so `Direct: Sized` still proves the bound after the staircase, as rustc does
    /// in either order.
    func testAChainReadAtEveryDepthProvesSizedInEitherOrder() throws {
        var traits = ["pub trait Chain80 {}", "pub trait Stair60: Chain0 {}"]
        traits += (0 ..< 80).map { "pub trait Chain\($0): Chain\($0 + 1) {}" }
        traits += (1 ..< 60).map { "pub trait Stair\($0): Stair\($0 + 1) + Chain0 {}" }
        let report = try analyzeMembers([("src/main.rs", .rust, "", traits.joined(separator: "\n") + """

        pub trait Direct: Sized {}
        pub trait Late: Stair1 + Direct {}
        pub trait Early: Direct + Stair1 {}
        \(Self.walkBothOrders)
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run"]), [
            "Wrap.run -> Wrap.early receiver added",
            "Wrap.run -> Wrap.late receiver added"
        ])
    }

    /// rustc rejects a cycle of supertraits, but the analysis reads code that may not compile. A cycle under a wide
    /// diamond keeps the answers of the traits above the trait it returns to from being kept, so only the work cap
    /// bounds how often the proof reads them again. A trait the proof has not read, such as `Direct: Sized`, still
    /// proves the bound in either order.
    func testATraitPastACyclicHierarchyStillProvesSized() throws {
        var traits = ["pub trait Left0: Top {}", "pub trait Right0: Top {}"]
        for level in 1 ... 20 {
            let bounds = "Left\(level - 1) + Right\(level - 1)"
            traits += ["pub trait Left\(level): \(bounds) {}", "pub trait Right\(level): \(bounds) {}"]
        }
        let report = try analyzeMembers([("src/main.rs", .rust, "", traits.joined(separator: "\n") + """

        pub trait Top: Left20 + Right20 {}
        pub trait Direct: Sized {}
        pub trait Late: Top + Direct {}
        pub trait Early: Direct + Top {}
        \(Self.walkBothOrders)
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run"]), [
            "Wrap.run -> Wrap.early receiver added",
            "Wrap.run -> Wrap.late receiver added"
        ])
    }

    /// Calls that need the relaxed associated types `Late` and `Early` `Sized`, which only their traits' supertraits
    /// prove, from a generic with no other bound.
    private static let walkBothOrders = """
    pub trait Walk {
        type Late: ?Sized + Late;
        type Early: ?Sized + Early;
    }
    pub struct Wrap<T>(T);
    pub trait Pick { fn late() -> u8; fn early() -> u8; }
    impl<T: Walk> Pick for Wrap<T> { fn late() -> u8 { 0 } fn early() -> u8 { 0 } }
    impl<T: Walk> Wrap<T> where <T as Walk>::Late: Sized { fn late() -> u8 { 1 } }
    impl<T: Walk> Wrap<T> where <T as Walk>::Early: Sized { fn early() -> u8 { 1 } }
    impl<T: Walk> Wrap<T> { fn run() -> u8 { Self::late() + Self::early() } }
    fn main() {}
    """
}
