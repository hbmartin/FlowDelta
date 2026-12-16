@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// What a Rust type name binds to after PR #91: an import from a crate outside the analysis under a primitive's
/// name, and a builtin prelude name that a standard module's glob brings in.
///
/// No trait impl in a block is linked, so where the inherent function may not apply to a block's type, the call
/// stays unresolved rather than reaching the block's impl of `Choose`.
final class PR91RustTypeBindingTests: XCTestCase {
    /// A dependency outside the analysis may export a type under a snake case name, as with
    /// `pub type text_slice = str`, so importing it under a primitive's name leaves the type's size unknown rather
    /// than the primitive's. The dependency itself is a module, which leaves the primitive.
    func testADependencyImportUnderAPrimitivesNameIsUncertain() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: ?Sized> Holder<T> { fn choose() where T: Sized {} }
        pub trait Choose { fn choose(); }
        mod deps {
            use dependency::text_slice as u8;
            use dependency as u32;
            use crate::{Choose, Holder};
            impl Choose for Holder<u8> { fn choose() {} }
            impl Holder<u8> { fn text() { Self::choose() } }
            impl Holder<u32> { fn root() { Self::choose() } }
            fn block() {
                use dependency::text_slice as u16;
                impl Holder<u16> { fn inner() { Self::choose() } }
            }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "deps.Holder<u8>.text", "deps.Holder<u16>.inner", "deps.Holder<u32>.root"
        ]), [
            "deps.Holder<u16>.inner -> ?choose - added",
            "deps.Holder<u32>.root -> Holder.choose receiver added",
            "deps.Holder<u8>.text -> ?choose - added"
        ])
    }
}
