@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust `Self::` paths after PR #91: whether an associated type is `Sized` through the trait instance that
/// declares it, compared by the identity of its trait and arguments, and through the traits its bounds name.
final class PR91RustAssociatedTypeTests: XCTestCase {
    /// The bounds of the trait instance a projection names decide its size before a bound on other arguments can
    /// make it unknown, in whichever order the bounds come. An impl's bounds come before its function's, so each
    /// pair below puts the instance that decides first in one function and last in the other.
    func testTheProjectedTraitInstanceDecidesBeforeAnotherOne() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Walk<X> { type Stride: ?Sized; }
        pub struct Wrap<T>(T);
        impl<T: Walk<u8>> Wrap<T> where <T as Walk<u8>>::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<T: Walk<u8>> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl<T: Walk<u8> + Walk<u8, Stride: Sized>> Wrap<T> {
            fn constrained_first() -> u8 where T: Walk<u16, Stride = u8> { Self::pick() }
        }
        impl<T: Walk<u8> + Walk<u16, Stride = u8>> Wrap<T> {
            fn constrained_last() -> u8 where T: Walk<u8, Stride: Sized> { Self::pick() }
        }
        impl<T: Walk<u8> + Walk<u8, Stride = u8>> Wrap<T> {
            fn bound_first() -> u8 where T: Walk<u16, Stride = u8> { Self::pick() }
        }
        impl<T: Walk<u8> + Walk<u16, Stride = u8>> Wrap<T> {
            fn bound_last() -> u8 where T: Walk<u8, Stride = u8> { Self::pick() }
        }
        impl<T: Walk<u8> + Walk<u8, Stride = str>> Wrap<T> {
            fn unsized_first() -> u8 where T: Walk<u16, Stride: Sized> { Self::pick() }
        }
        impl<T: Walk<u8> + Walk<u16, Stride: Sized>> Wrap<T> {
            fn unsized_last() -> u8 where T: Walk<u8, Stride = str> { Self::pick() }
        }
        impl<T: Walk<u8> + Walk<u16, Stride = u8>> Wrap<T> { fn other_first() -> u8 { Self::pick() } }
        impl<T: Walk<u8>> Wrap<T> { fn other_last() -> u8 where T: Walk<u16, Stride = u8> { Self::pick() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "Wrap.constrained_first", "Wrap.constrained_last", "Wrap.bound_first", "Wrap.bound_last",
            "Wrap.unsized_first", "Wrap.unsized_last", "Wrap.other_first", "Wrap.other_last"
        ]), [
            "Wrap.bound_first -> Wrap.pick receiver added",
            "Wrap.bound_last -> Wrap.pick receiver added",
            "Wrap.constrained_first -> Wrap.pick receiver added",
            "Wrap.constrained_last -> Wrap.pick receiver added",
            "Wrap.other_first -> ?pick - added",
            "Wrap.other_last -> ?pick - added",
            "Wrap.unsized_first -> <Wrap as Pick>.pick receiver added",
            "Wrap.unsized_last -> <Wrap as Pick>.pick receiver added"
        ])
    }

    /// A trait instance's arguments are the types they name where they are written, so a proof about
    /// `Walk<Key>` with one module's `Key` says nothing about `Walk<Key>` with another's, and a proof about the same
    /// `Key` under another name holds, whether a constraint or a predicate states it. A type parameter that both
    /// impls of one module name the same way is the same argument.
    func testTraitArgumentsCompareByTheTypesTheyName() throws {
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
            impl<T: Walk<Key>> Wrap<T> where <T as Walk<Key>>::Stride: Sized { fn pick() -> u8 { 4 } }
            impl<T: Walk<Key>> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
            pub struct Pair<T, X>(T, X);
            impl<T: Walk<X>, X> Pair<T, X> where <T as Walk<X>>::Stride: Sized { fn pick() -> u8 { 4 } }
            impl<T: Walk<X>, X> Pick for Pair<T, X> { fn pick() -> u8 { 3 } }
            impl<T: Walk<X> + Walk<X, Stride: Sized>, X> Pair<T, X> { fn generic() -> u8 { Self::pick() } }
            """),
            ("src/second.rs", .rust, "", """
            use crate::{Pick, Walk, Wrap};
            use crate::first::Key as FirstKey;
            pub struct Key;
            impl<T: Walk<FirstKey> + Walk<Key, Stride: Sized>> Wrap<T> { fn constrained() -> u8 { Self::pick() } }
            impl<T: Walk<FirstKey>> Wrap<T> where <T as Walk<Key>>::Stride: Sized { fn stated() -> u8 { Self::pick() } }
            impl<T: Walk<FirstKey> + Walk<FirstKey, Stride: Sized>> Wrap<T> { fn renamed() -> u8 { Self::pick() } }
            impl<T: Walk<FirstKey>> Wrap<T> where <T as Walk<FirstKey>>::Stride: Sized {
                fn renamed_stated() -> u8 { Self::pick() }
            }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: [
            "Wrap.constrained", "Wrap.stated", "Wrap.renamed", "Wrap.renamed_stated", "Pair.generic"
        ]), [
            "Pair.generic -> Pair.pick receiver added",
            "Wrap.constrained -> ?pick - added",
            "Wrap.renamed -> Wrap.pick receiver added",
            "Wrap.renamed_stated -> Wrap.pick receiver added",
            "Wrap.stated -> <Wrap as Pick>.pick receiver added"
        ])
    }

    /// A predicate on `<T as Walk>::Stride` names the trait `Walk` where the predicate is written, so it says
    /// nothing about the projection of another module's `Walk` that is spelled the same way.
    func testAProjectionSpelledTheSameMayNameAnotherTrait() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", """
            mod first;
            mod second;
            pub trait Pick { fn pick() -> u8; }
            pub struct Wrap<T>(T);
            """),
            ("src/first.rs", .rust, "", """
            use crate::{Pick, Wrap};
            pub trait Walk { type Stride: ?Sized; }
            impl<T: Walk> Wrap<T> where <T as Walk>::Stride: Sized { fn pick() -> u8 { 4 } }
            impl<T: Walk> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
            """),
            ("src/second.rs", .rust, "", """
            use crate::{Pick, Wrap};
            use crate::first::Walk as FirstWalk;
            pub trait Walk { type Stride: ?Sized; }
            impl<T: FirstWalk + Walk> Wrap<T> where <T as Walk>::Stride: Sized { fn other() -> u8 { Self::pick() } }
            impl<T: FirstWalk + Walk> Wrap<T> where <T as FirstWalk>::Stride: Sized { fn same() -> u8 { Self::pick() } }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.other", "Wrap.same"]), [
            "Wrap.other -> <Wrap as Pick>.pick receiver added",
            "Wrap.same -> Wrap.pick receiver added"
        ])
    }

    /// A bound implies `Sized` only when its name means the standard trait where the associated type is declared:
    /// a module's own `Copy` or `Clone` may be implemented for `str`, so `?Sized + Copy` with it leaves the type
    /// unsized, while a path in `std` or `core` still proves it `Sized`.
    func testALocalTraitNamedLikeAStandardOneProvesNothing() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } }
        pub trait Copy {}
        pub trait Clone {}
        pub trait Walk {
            type Copied: ?Sized + Copy;
            type Cloned: ?Sized + Clone;
            type Marked: ?Sized + std::marker::Copy;
            type Core: ?Sized + core::clone::Clone;
        }
        pub struct Copies<W: Walk>(u8, W::Copied);
        pub struct Clones<W: Walk>(u8, W::Cloned);
        pub struct Marks<W: Walk>(u8, W::Marked);
        pub struct Cores<W: Walk>(u8, W::Core);
        impl<W: Walk> Holder<Copies<W>> { fn copied() -> u8 { Self::choose() } }
        impl<W: Walk> Holder<Clones<W>> { fn cloned() -> u8 { Self::choose() } }
        impl<W: Walk> Holder<Marks<W>> { fn marked() -> u8 { Self::choose() } }
        impl<W: Walk> Holder<Cores<W>> { fn core() -> u8 { Self::choose() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "Holder<Copies<W>>.copied", "Holder<Clones<W>>.cloned", "Holder<Marks<W>>.marked", "Holder<Cores<W>>.core"
        ]), [
            "Holder<Clones<W>>.cloned -> ?choose - added",
            "Holder<Copies<W>>.copied -> ?choose - added",
            "Holder<Cores<W>>.core -> Holder.choose receiver added",
            "Holder<Marks<W>>.marked -> Holder.choose receiver added"
        ])
    }

    /// The name of an associated type's bound resolves where its trait is declared, not where the projection is
    /// read, so a reader's own `Copy` changes nothing, and a trait's module's own `Copy` proves nothing.
    func testAnAssociatedTypesBoundResolvesWhereItsTraitIsDeclared() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", """
            mod reader;
            mod step;
            mod walk;
            pub struct Holder<T: ?Sized>(Box<T>);
            impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } }
            """),
            ("src/walk.rs", .rust, "", """
            pub trait Walk { type Copied: ?Sized + Copy; }
            """),
            ("src/step.rs", .rust, "", """
            pub trait Copy {}
            pub trait Step { type Copied: ?Sized + Copy; }
            """),
            ("src/reader.rs", .rust, "", """
            use crate::Holder;
            use crate::step::Step;
            use crate::walk::Walk;
            pub trait Copy {}
            pub struct Walks<W: Walk>(u8, W::Copied);
            pub struct Steps<S: Step>(u8, S::Copied);
            impl<W: Walk> Holder<Walks<W>> { fn walked() -> u8 { Self::choose() } }
            impl<S: Step> Holder<Steps<S>> { fn stepped() -> u8 { Self::choose() } }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["Holder<Walks<W>>.walked", "Holder<Steps<S>>.stepped"]), [
            "Holder<Steps<S>>.stepped -> ?choose - added",
            "Holder<Walks<W>>.walked -> Holder.choose receiver added"
        ])
    }
}
