@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Whether a Rust associated type is `Sized` after PR #99: each type read where it is written, with the generics of
/// the item that declares them, including const generics, and no others.
final class PR99RustSizingBinderTests: XCTestCase {
    /// A binding in an impl's header, such as `Walk<Stride = Slice>`, names the type `Slice` the header sees, here
    /// the module's unsized struct, which a method's generic of the same name does not hide; rustc runs the trait's
    /// function. A binding in the method's own bounds names the method's generic, which is `Sized`.
    func testABindingIsSizedWhereItIsWritten() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Pick { fn pick() -> u8; }
        pub trait Walk { type Stride: ?Sized; }
        pub struct Wrap<T>(T);
        pub struct Slice([u8]);
        impl<T: Walk> Wrap<T> where <T as Walk>::Stride: Sized { fn pick() -> u8 { 4 } }
        impl<T: Walk> Pick for Wrap<T> { fn pick() -> u8 { 3 } }
        impl<T: Walk + Walk<Stride = Slice>> Wrap<T> { fn run<Slice>() -> u8 { Self::pick() } }
        impl<T: Walk> Wrap<T> { fn generic<Slice>() -> u8 where T: Walk<Stride = Slice> { Self::pick() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Wrap.run", "Wrap.generic"]), [
            "Wrap.generic -> Wrap.pick receiver added",
            "Wrap.run -> <Wrap as Pick>.pick receiver added"
        ])
    }
}
