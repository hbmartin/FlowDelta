@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Whether a Rust type is `Sized` after PR #103: a trait that an explicit import names inside a block that declares
/// its own trait of the name, and a hierarchy of supertraits whose answers depend neither on the order of its bounds
/// nor on its depth.
final class PR103RustSizingTests: XCTestCase {
    /// An import in a block binds its name there, so `use crate::Walk;` and `use crate::Walk as Alias;` in a block
    /// inside one that declares its own `Walk` name the module's `Walk`, as a module's import of another name does.
    /// The caller's binding on the module's trait then proves the candidate's bound, and rustc runs the inherent
    /// function. A block that declares its own `Walk` inside the import's block binds the name again, so its binding
    /// proves nothing and rustc runs the trait's function.
    func testAnImportInABlockNamesTheTraitItImports() throws {
        let report = try analyzeMembers([("src/main.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Walk { type Stride: ?Sized; }
        pub struct Wrap<T>(T);
        impl<T: Walk> Wrap<T> where <T as Walk>::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<T: Walk> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl Walk for u8 { type Stride = u8; }
        use crate::Walk as Moved;
        pub fn outer() -> u8 {
            trait Walk { type Stride: ?Sized; }
            {
                use crate::Walk;
                impl<T: Walk + Walk<Stride = u8>> Wrap<T> { fn imported() -> u8 { Self::pick() } }
            }
            {
                use crate::Walk as Alias;
                impl<T: Alias + Alias<Stride = u8>> Wrap<T> { fn aliased() -> u8 { Self::pick() } }
            }
            impl<T: Moved + Moved<Stride = u8>> Wrap<T> { fn moved() -> u8 { Self::pick() } }
            {
                use crate::Walk;
                {
                    trait Walk { type Stride: ?Sized; }
                    impl<T: crate::Walk + Walk<Stride = u8>> Wrap<T> { fn shadowed() -> u8 { Self::pick() } }
                }
            }
            0
        }
        fn main() {
            assert_eq!(Wrap::<u8>::imported(), 4);
            assert_eq!(Wrap::<u8>::aliased(), 4);
            assert_eq!(Wrap::<u8>::moved(), 4);
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.imported", "Wrap.aliased", "Wrap.moved", "Wrap.shadowed"]), [
            "Wrap.aliased -> Wrap.pick receiver added",
            "Wrap.imported -> Wrap.pick receiver added",
            "Wrap.moved -> Wrap.pick receiver added",
            "Wrap.shadowed -> <Wrap as Pick>.pick receiver added"
        ])
    }

    /// Each configuration declares `Late` and `Early` once, in one of two conditional modules. With the feature on,
    /// `Late` names a chain of 63 supertraits that ends in `Direct: Sized` before it names `Direct`, and `Early` names
    /// `Direct` first. With it off, each names only the chain. Every declaration proves `Sized`, as rustc does with
    /// the feature on and off, so neither the order of the bounds nor that of the declarations changes the answer.
    func testConditionalDeclarationsProveSizedInEitherOrder() throws {
        let report = try analyzeMembers([("src/main.rs", .rust, "", Self.conditionalHierarchy(links: 63))])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run"]), [
            "Wrap.run -> Wrap.early receiver added",
            "Wrap.run -> Wrap.late receiver added"
        ])
    }

    /// A chain of 300 supertraits, far deeper than the 64 that the proof once read, ends in `Sized`, which rustc
    /// proves however deep the chain is. The proof reads the chain without a limit on its depth, and without a stack
    /// frame for each trait.
    func testAChainOfThreeHundredSupertraitsProvesSized() throws {
        var traits = (0 ..< 299).map { "pub trait Chain\($0): Chain\($0 + 1) {}" }
        traits.append("pub trait Chain299: Sized {}")
        let report = try analyzeMembers([("src/main.rs", .rust, "", traits.joined(separator: "\n") + """

        pub trait Late: Chain0 {}
        pub trait Early: Chain0 {}
        \(Self.walkBothOrders)
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run"]), [
            "Wrap.run -> Wrap.early receiver added",
            "Wrap.run -> Wrap.late receiver added"
        ])
    }

    /// rustc rejects a cycle of supertraits, but the analysis reads code that may not compile. A trait that reaches
    /// only a cycle and a trait with no supertraits proves nothing whichever order its bounds are in, so the size is
    /// unknown. A cycle that also reaches `Direct: Sized` proves it, from every trait on the cycle, however long it
    /// is.
    func testACycleLeavesTheSizeUnknownUnlessItReachesSized() throws {
        var traits = (0 ..< 99).map { "pub trait Ring\($0): Ring\($0 + 1) {}" }
        traits += ["pub trait Ring99: Ring0 {}", "pub trait Direct: Sized {}", "pub trait Plain {}"]
        traits += (0 ..< 99).map { "pub trait Exit\($0): Exit\($0 + 1) {}" }
        traits.append("pub trait Exit99: Exit0 + Direct {}")
        let report = try analyzeMembers([("src/lib.rs", .rust, "", traits.joined(separator: "\n") + """

        pub trait Before: Ring0 + Plain {}
        pub trait After: Plain + Ring50 {}
        pub trait Walk {
            type Before: ?Sized + Before;
            type After: ?Sized + After;
            type Exit: ?Sized + Exit0;
        }
        pub struct Wrap<T>(T);
        pub trait Pick { fn before() -> u8; fn after() -> u8; fn exit() -> u8; }
        impl<T: Walk> Pick for Wrap<T> { fn before() -> u8 { 0 } fn after() -> u8 { 0 } fn exit() -> u8 { 0 } }
        impl<T: Walk> Wrap<T> where <T as Walk>::Before: Sized { fn before() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> where <T as Walk>::After: Sized { fn after() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> where <T as Walk>::Exit: Sized { fn exit() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> { fn run() -> u8 { Self::before() + Self::after() + Self::exit() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run"]), [
            "Wrap.run -> ?after - added",
            "Wrap.run -> ?before - added",
            "Wrap.run -> Wrap.exit receiver added"
        ])
    }

    /// Eight calls need associated types `Sized` that only `Late`'s last bound, `Direct: Sized`, proves. Its first
    /// bound reaches eight chains deeper than 64 traits from every step of a staircase, which rustc reads quickly. The
    /// analysis reads that hierarchy once for all the calls, so on one worker the function deltas and the call graph
    /// built alongside them take well under a second, where reading it again for each call at each depth took over
    /// eight. The test counts the processor time of the process, which a loaded machine stretches far less than the
    /// time on the clock.
    func testEightCallsReadADeepHierarchyOnce() async throws {
        let text = Self.staircase(chains: 8, length: 80, stairs: 64, sites: 8)
        let comparison = RevisionComparison(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            files: [FileComparison(
                old: SourceSnapshot(path: "src/lib.rs", revision: RevisionIdentity("base"), language: .rust, text: ""),
                new: SourceSnapshot(
                    path: "src/lib.rs",
                    revision: RevisionIdentity("target"),
                    language: .rust,
                    text: text
                )
            )]
        )
        var triaged = (clock: ContinuousClock.now, processor: Self.processorTime())
        var built: (clock: ContinuousClock.Instant, processor: Double)?
        var report: RevisionFlowDeltaReport?
        for try await event in FlowDeltaAnalyzer().analysisEvents(for: comparison, maximumConcurrency: 1) {
            switch event {
            case .fileTriaged:
                triaged = (.now, Self.processorTime())
            case .callGraph:
                built = (.now, Self.processorTime())
            case let .finished(finished):
                report = finished
            default:
                break
            }
        }
        let functionDeltas = try XCTUnwrap(built)
        XCTAssertLessThan(
            functionDeltas.processor - triaged.processor, 4, "\(functionDeltas.clock - triaged.clock) on the clock"
        )
        let runs = Set((0 ..< 8).map { "Wrap.run\($0)" })
        XCTAssertEqual(
            try callEdges(in: XCTUnwrap(report), from: runs),
            (0 ..< 8).map { "Wrap.run\($0) -> Wrap.site\($0) receiver added" }
        )
    }

    /// Two conditional modules that each declare `Late` and `Early`, with `Late`'s chain to `Direct: Sized` first
    /// in the module that also names `Direct`, and `Early`'s last.
    private static func conditionalHierarchy(links: Int) -> String {
        var traits = ["pub trait Direct: Sized {}"]
        traits += (0 ..< links - 1).map { "pub trait Chain\($0): Chain\($0 + 1) {}" }
        traits.append("pub trait Chain\(links - 1): Direct {}")
        return traits.joined(separator: "\n") + """

        #[cfg(feature = "on")]
        mod gate {
            pub trait Late: super::Chain0 + super::Direct {}
            pub trait Early: super::Direct + super::Chain0 {}
        }
        #[cfg(not(feature = "on"))]
        mod gate {
            pub trait Late: super::Chain0 {}
            pub trait Early: super::Chain0 {}
        }
        pub use gate::{Early, Late};
        \(walkBothOrders)
        """
    }

    /// A staircase whose every step reaches `chains` chains of `length` traits that prove nothing, and `sites`
    /// calls that each need an associated type bounded by `Late: Stair0 + Direct` to be `Sized`.
    private static func staircase(chains: Int, length: Int, stairs: Int, sites: Int) -> String {
        var traits = ["pub trait Direct: Sized {}"]
        for chain in 0 ..< chains {
            traits += (0 ..< length - 1).map { "pub trait Chain\(chain)x\($0): Chain\(chain)x\($0 + 1) {}" }
            traits.append("pub trait Chain\(chain)x\(length - 1) {}")
        }
        let heads = (0 ..< chains).map { "Chain\($0)x0" }.joined(separator: " + ")
        traits += (0 ..< stairs - 1).map { "pub trait Stair\($0): Stair\($0 + 1) + \(heads) {}" }
        traits.append("pub trait Stair\(stairs - 1): \(heads) {}")
        traits.append("pub trait Late: Stair0 + Direct {}")
        let sites = 0 ..< sites
        let members = sites.map { "    type Site\($0): ?Sized + Late;" }.joined(separator: "\n")
        let names = sites.map { "fn site\($0)() -> u8" }.joined(separator: "; ")
        let zeros = sites.map { "fn site\($0)() -> u8 { 0 }" }.joined(separator: " ")
        let inherent = sites.map {
            "impl<T: Walk> Wrap<T> where <T as Walk>::Site\($0): Sized { fn site\($0)() -> u8 { 1 } }"
        }.joined(separator: "\n")
        let runs = sites.map { "    fn run\($0)() -> u8 { Self::site\($0)() }" }.joined(separator: "\n")
        return traits.joined(separator: "\n") + """

        pub trait Walk {
        \(members)
        }
        pub struct Wrap<T>(T);
        pub trait Pick { \(names); }
        impl<T: Walk> Pick for Wrap<T> { \(zeros) }
        \(inherent)
        impl<T: Walk> Wrap<T> {
        \(runs)
        }
        """
    }

    /// The processor time that every thread of the test's process has run for, in seconds.
    private static func processorTime() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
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
