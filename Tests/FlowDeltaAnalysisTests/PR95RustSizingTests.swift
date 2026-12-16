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

    /// A function's generic `Key` names no struct `Key`, so a predicate on `<T as Walk<Key>>::Stride` with the
    /// generic says nothing about the struct's, which rustc leaves unproven and so runs the trait's function. A
    /// constraint on the generic's instance makes the struct's unknown, as any instance with other arguments does.
    func testAGenericParameterIsNoNominalTypeOfItsName() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Walk<X> { type Stride: ?Sized; }
        pub struct Wrap<T>(T);
        pub struct Key;
        impl<T: Walk<Key>> Wrap<T> where <T as Walk<Key>>::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<T: Walk<Key>> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl<T: Walk<Key>> Wrap<T> {
            fn stated<Key>() -> u8 where T: Walk<Key>, <T as Walk<Key>>::Stride: Sized { Self::pick() }
            fn constrained<Key>() -> u8 where T: Walk<Key, Stride: Sized> { Self::pick() }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.stated", "Wrap.constrained"]), [
            "Wrap.constrained -> ?pick - added",
            "Wrap.stated -> <Wrap as Pick>.pick receiver added"
        ])
    }

    /// The same projection over the same generic, such as `<T as Has>::Item`, is the same trait argument in the
    /// caller's predicate or constraint and in the function's bound, which rustc proves `Sized`.
    func testIdenticalProjectionsOverTheSameParametersAreTheSameArgument() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Has { type Item; }
        pub trait Walk<X> { type Stride: ?Sized; }
        pub struct Wrap<T>(T);
        impl<T: Has + Walk<<T as Has>::Item>> Wrap<T> where <T as Walk<<T as Has>::Item>>::Stride: Sized {
            fn pick() -> u8 { 4 }
        }
        impl<T: Has + Walk<<T as Has>::Item>> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl<T: Has + Walk<<T as Has>::Item>> Wrap<T> where <T as Walk<<T as Has>::Item>>::Stride: Sized {
            fn stated() -> u8 { Self::pick() }
        }
        impl<T: Has + Walk<<T as Has>::Item> + Walk<<T as Has>::Item, Stride: Sized>> Wrap<T> {
            fn constrained() -> u8 { Self::pick() }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.stated", "Wrap.constrained"]), [
            "Wrap.constrained -> Wrap.pick receiver added",
            "Wrap.stated -> Wrap.pick receiver added"
        ])
    }

    /// A predicate or a binding on `<Subject<T> as Walk<Key>>::Stride` is about the `Subject` its module names, so
    /// one module's says nothing about another module's `Subject`, even with the same `Key` under another name. Only
    /// a binding on the other module's `Subject`, under an alias, decides its size, as `str` here; rustc runs the
    /// trait's function in each case, from the impl that sets `Stride = str`, which the sizes do not read.
    func testAProjectionsOwnerIsTheTypeItsModuleNames() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", """
            mod first;
            mod second;
            pub trait Pick { fn pick() -> u8; }
            pub trait Walk<X> { type Stride: ?Sized; }
            pub struct Wrap<T>(T);
            """),
            ("src/first.rs", .rust, "", """
            use crate::{Pick, Walk, Wrap};
            pub struct Key;
            pub struct Subject<T>(T);
            impl<T> Walk<Key> for Subject<T> { type Stride = str; }
            impl<T> Wrap<T> where <Subject<T> as Walk<Key>>::Stride: Sized { fn pick() -> u8 { 4 } }
            impl<T> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
            """),
            ("src/second.rs", .rust, "", """
            use crate::{Pick, Walk, Wrap};
            use crate::first::Key as FirstKey;
            use crate::first::Subject as FirstSubject;
            pub struct Subject<T>(T);
            impl<T> Walk<FirstKey> for Subject<T> { type Stride = u8; }
            impl<T> Wrap<T> where <Subject<T> as Walk<FirstKey>>::Stride: Sized { fn stated() -> u8 { Self::pick() } }
            impl<T> Wrap<T> where Subject<T>: Walk<FirstKey, Stride = u8> { fn bound() -> u8 { Self::pick() } }
            impl<T> Wrap<T>
            where
                <Subject<T> as Walk<FirstKey>>::Stride: Sized,
                FirstSubject<T>: Walk<FirstKey, Stride = str>,
            {
                fn proven() -> u8 { Self::pick() }
            }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.stated", "Wrap.bound", "Wrap.proven"]), [
            "Wrap.bound -> ?pick - added",
            "Wrap.proven -> <Wrap as Pick>.pick receiver added",
            "Wrap.stated -> ?pick - added"
        ])
    }

    /// A candidate's projection on its own parameter is about the caller's type that the call fills it with, so with
    /// `Pair<U, T>` for `impl<T, U> Pair<T, U>`, `<U as Walk>::Stride` is the caller's `<T as Walk>::Stride`: a
    /// binding on the caller's `T` decides it, and one on the caller's `U` says nothing about it.
    func testAProjectionsOwnerIsTheCallersTypeThatFillsIt() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Walk { type Stride: ?Sized; }
        pub struct Pair<A, B>(A, B);
        impl<T, U: Walk> Pair<T, U> where <U as Walk>::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<T, U: Walk> Pick for Pair<T, U> { fn pick() -> u8 { 3 } }
        impl<U: Walk, T: Walk + Walk<Stride = u8>> Pair<U, T> { fn bound() -> u8 { Self::pick() } }
        impl<U: Walk + Walk<Stride = u8>, T: Walk> Pair<U, T> { fn unproven() -> u8 { Self::pick() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Pair.bound", "Pair.unproven"]), [
            "Pair.bound -> Pair.pick receiver added",
            "Pair.unproven -> <Pair as Pick>.pick receiver added"
        ])
    }

    /// A trait in the analysis implies `Sized` when a supertrait does, after its name or as a `Self` predicate, and
    /// through another trait in the analysis, whatever its name. A trait without supertraits proves nothing, and a
    /// supertrait that may or may not be the standard one, or a cycle, leaves the size unknown.
    func testAnIndexedSupertraitProvesSized() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use dep::Into;
        pub trait Clone: Sized {}
        pub trait Copy where Self: Sized {}
        pub trait Default: Clone {}
        pub trait Fixed: Sized {}
        pub trait From {}
        pub trait Left: Right {}
        pub trait Right: Left {}
        mod dep {
            use foreign::Clone;
            pub trait Into: Clone {}
        }
        pub trait Walk {
            type Cloned: ?Sized + Clone;
            type Copied: ?Sized + Copy;
            type Chained: ?Sized + Default;
            type Fixed: ?Sized + Fixed;
            type Plain: ?Sized + From;
            type Unknown: ?Sized + Into;
            type Cyclic: ?Sized + Left;
        }
        pub struct Wrap<T>(T);
        pub trait Pick {
            fn cloned() -> u8; fn copied() -> u8; fn chained() -> u8; fn fixed() -> u8;
            fn plain() -> u8; fn unknown() -> u8; fn cyclic() -> u8;
        }
        impl<T: Walk> Pick for Wrap<T> {
            fn cloned() -> u8 { 0 } fn copied() -> u8 { 0 } fn chained() -> u8 { 0 } fn fixed() -> u8 { 0 }
            fn plain() -> u8 { 0 } fn unknown() -> u8 { 0 } fn cyclic() -> u8 { 0 }
        }
        impl<T: Walk> Wrap<T> where <T as Walk>::Cloned: Sized { fn cloned() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> where <T as Walk>::Copied: Sized { fn copied() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> where <T as Walk>::Chained: Sized { fn chained() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> where <T as Walk>::Fixed: Sized { fn fixed() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> where <T as Walk>::Plain: Sized { fn plain() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> where <T as Walk>::Unknown: Sized { fn unknown() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> where <T as Walk>::Cyclic: Sized { fn cyclic() -> u8 { 1 } }
        impl<T: Walk> Wrap<T> {
            fn run() -> u8 {
                Self::cloned() + Self::copied() + Self::chained() + Self::fixed()
                    + Self::plain() + Self::unknown() + Self::cyclic()
            }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run"]), [
            "Wrap.run -> <Wrap as Pick>.plain receiver added",
            "Wrap.run -> ?cyclic - added",
            "Wrap.run -> ?unknown - added",
            "Wrap.run -> Wrap.chained receiver added",
            "Wrap.run -> Wrap.cloned receiver added",
            "Wrap.run -> Wrap.copied receiver added",
            "Wrap.run -> Wrap.fixed receiver added"
        ])
    }
}
