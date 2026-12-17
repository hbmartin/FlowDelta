@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Whether a Rust type is `Sized` after PR #103: a trait that an explicit import names inside a block that declares
/// its own trait of the name.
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
}
