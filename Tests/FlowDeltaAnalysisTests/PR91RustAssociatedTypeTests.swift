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
}
