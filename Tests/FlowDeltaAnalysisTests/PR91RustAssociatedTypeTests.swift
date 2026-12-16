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
}
