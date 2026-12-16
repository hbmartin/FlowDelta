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

    /// The same standard glob in sibling blocks brings in the same `std::io::Result`, so the same bound text names
    /// the same type in both, whether the bound is `Fn` sugar or names its argument.
    func testTheSameStandardGlobInSiblingBlocksIsTheSameType() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Wrap<F>(F);
        pub trait Run { fn run() -> u8; fn read() -> u8 { 27 } }
        const _: () = {
            use std::io::*;
            impl<F: Fn() -> Result<u8>> Wrap<F> { fn read() -> u8 { 21 } }
        };
        const _: () = {
            use std::io::*;
            impl<F: Fn() -> Result<u8>> Run for Wrap<F> { fn run() -> u8 { Self::read() } }
        };
        pub struct Pack<F>(F);
        pub trait Load { fn load() -> u8; fn get() -> u8 { 37 } }
        const _: () = {
            use std::io::*;
            impl<F: From<Result<u8>>> Pack<F> { fn get() -> u8 { 31 } }
        };
        const _: () = {
            use std::io::*;
            impl<F: From<Result<u8>>> Load for Pack<F> { fn load() -> u8 { Self::get() } }
        };
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(" as ") }, [
            "<Pack as Load>.load -> Pack.get receiver added",
            "<Wrap as Run>.run -> Wrap.read receiver added"
        ])
    }

    /// A module's glob of `std::io` brings the same `std::io::Result` into each block of the module and into each
    /// module that globs it, and an explicit import of `std::io::Result` names that type too. `Fn` sugar keeps a
    /// bound to one module, so it is read across blocks.
    func testAStandardGlobsOwnTypeIsTheTypeAnImportNames() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Wrap<F>(F);
        pub trait Run { fn run() -> u8; fn read() -> u8 { 27 } }
        mod blocks {
            use std::io::*;
            use crate::{Run, Wrap};
            const _: () = { impl<F: Fn() -> Result<u8>> Wrap<F> { fn read() -> u8 { 21 } } };
            const _: () = { impl<F: Fn() -> Result<u8>> Run for Wrap<F> { fn run() -> u8 { Self::read() } } };
        }
        pub struct Kept<F>(F);
        pub trait Keep { fn keep() -> u8; fn hold() -> u8 { 47 } }
        mod mixed {
            use std::io::*;
            use crate::{Keep, Kept};
            const _: () = { impl<F: Fn() -> Result<u8>> Kept<F> { fn hold() -> u8 { 41 } } };
            const _: () = {
                use std::io::Result;
                impl<F: Fn() -> Result<u8>> Keep for Kept<F> { fn keep() -> u8 { Self::hold() } }
            };
        }
        pub struct Pack<F>(F);
        pub trait Load { fn load() -> u8; fn get() -> u8 { 37 } }
        mod getter {
            use std::io::*;
            use crate::Pack;
            impl<F: From<Result<u8>>> Pack<F> { fn get() -> u8 { 31 } }
        }
        mod loader {
            use std::io::*;
            use crate::{Load, Pack};
            impl<F: From<Result<u8>>> Load for Pack<F> { fn load() -> u8 { Self::get() } }
        }
        pub struct Held<F>(F);
        pub trait Hold { fn grip() -> u8; fn clasp() -> u8 { 57 } }
        mod clasper {
            use std::io::*;
            use crate::Held;
            impl<F: From<Result<u8>>> Held<F> { fn clasp() -> u8 { 51 } }
        }
        mod gripper {
            use std::io::Result;
            use crate::{Hold, Held};
            impl<F: From<Result<u8>>> Hold for Held<F> { fn grip() -> u8 { Self::clasp() } }
        }
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(" as ") }, [
            "blocks.<Wrap as Run>.run -> blocks.Wrap.read receiver added",
            "gripper.<Held as Hold>.grip -> clasper.Held.clasp receiver added",
            "loader.<Pack as Load>.load -> getter.Pack.get receiver added",
            "mixed.<Kept as Keep>.keep -> mixed.Kept.hold receiver added"
        ])
    }
}
