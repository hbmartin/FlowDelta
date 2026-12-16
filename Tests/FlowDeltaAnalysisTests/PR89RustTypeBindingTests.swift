@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// What a bare Rust type name binds to after PR #89, block by block: a block's own item or alias, then the block's
/// imports in the type namespace, then its globs, then the enclosing blocks and the module. A standard module's glob
/// can bring in its own `Result`, and a primitive's name keeps its type unless a type takes it.
///
/// No trait impl in a block is linked, so where the inherent function does not apply to a block's type, the call
/// stays unresolved rather than reaching the block's impl of `Choose`.
final class PR89RustTypeBindingTests: XCTestCase {
    /// `std::thread::*` and `std::io::*` each bring in their own one-parameter `Result`, so the same bound text in
    /// sibling blocks names two types, whether the bound is `Fn` sugar or names its argument. A glob of a module
    /// without its own `Result` leaves the prelude's.
    func testAStandardGlobsOwnResultIsADifferentType() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Wrap<F>(F);
        pub trait Run { fn run() -> u8; fn read() -> u8 { 27 } }
        const _: () = {
            use std::thread::*;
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
            use std::thread::*;
            impl<F: From<Result<u8>>> Load for Pack<F> { fn load() -> u8 { Self::get() } }
        };
        pub struct Kept<F>(F);
        pub trait Keep { fn keep() -> u8; fn hold() -> u8 { 47 } }
        const _: () = {
            use std::cmp::*;
            impl<F: Fn() -> Result<u8, u8>> Kept<F> { fn hold() -> u8 { 41 } }
        };
        const _: () = { impl<F: Fn() -> Result<u8, u8>> Keep for Kept<F> { fn keep() -> u8 { Self::hold() } } };
        pub struct Held<F>(F);
        pub trait Hold { fn grip() -> u8; fn clasp() -> u8 { 57 } }
        const _: () = {
            use std::cmp::*;
            impl<F: From<Result<u8, u8>>> Held<F> { fn clasp() -> u8 { 51 } }
        };
        const _: () = { impl<F: From<Result<u8, u8>>> Hold for Held<F> { fn grip() -> u8 { Self::clasp() } } };
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(" as ") }, [
            "<Held as Hold>.grip -> Held.clasp receiver added",
            "<Kept as Keep>.keep -> Kept.hold receiver added",
            "<Pack as Load>.load -> ?get - added",
            "<Wrap as Run>.run -> ?read - added"
        ])
    }

    /// A block's own alias takes a builtin prelude name in that block only, so the prelude's `String` in a sibling
    /// block is another type, whether the bound is `Fn` sugar or names its argument.
    func testABlockAliasOfAPreludeNameIsAnotherType() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Wrap<T>(T);
        pub trait Run { fn run() -> u8; fn read() -> u8 { 27 } }
        const _: () = {
            type String = u8;
            impl<T: Fn(String)> Wrap<T> { fn read() -> u8 { 21 } }
        };
        const _: () = { impl<T: Fn(String)> Run for Wrap<T> { fn run() -> u8 { Self::read() } } };
        pub struct Pack<T>(T);
        pub trait Load { fn load() -> u8; fn get() -> u8 { 37 } }
        const _: () = {
            type String = u8;
            impl<T: From<String>> Pack<T> { fn get() -> u8 { 31 } }
        };
        const _: () = { impl<T: From<String>> Load for Pack<T> { fn load() -> u8 { Self::get() } } };
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(" as ") }, [
            "<Pack as Load>.load -> ?get - added",
            "<Wrap as Run>.run -> ?read - added"
        ])
    }

    /// A glob in an inner block binds a name the glob's module declares over an item of the same name that an
    /// enclosing block declares.
    func testAnInnerBlocksGlobShadowsAnOuterBlocksItem() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } }
        pub trait Choose { fn choose() -> u8; }
        mod alts { pub struct Local(pub [u8]); }
        fn outer() {
            struct Local(u8);
            {
                use crate::alts::*;
                impl Choose for Holder<Local> { fn choose() -> u8 { 9 } }
                impl Holder<Local> { fn globbed() -> u8 { Self::choose() } }
            }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Holder<Local>.globbed"]), [
            "Holder<Local>.globbed -> ?choose - added"
        ])
    }

    /// An import of a function binds no type, so an enclosing block's alias of the same name still names the type.
    func testAValueImportLeavesAnOuterBlocksAlias() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } }
        pub trait Choose { fn choose() -> u8; }
        pub type Target = str;
        mod values { pub fn Target() {} }
        fn outer() {
            type Target = u8;
            {
                use crate::values::Target;
                impl Choose for Holder<Target> { fn choose() -> u8 { 9 } }
                impl Holder<Target> { fn valued() -> u8 { Self::choose() } }
            }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Holder<Target>.valued"]), [
            "Holder<Target>.valued -> Holder.choose receiver added"
        ])
    }

    /// A block's alias named like a standard lock is the alias in that block, not the lock.
    func testABlockAliasHidesAStandardLock() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use std::sync::Mutex;
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } }
        pub trait Choose { fn choose() -> u8; }
        pub struct Tail<T>(T, [u8]);
        fn outer() {
            type Mutex<T> = Tail<T>;
            impl Choose for Holder<Mutex<u8>> { fn choose() -> u8 { 9 } }
            impl Holder<Mutex<u8>> { fn aliased() -> u8 { Self::choose() } }
        }
        impl Holder<Mutex<u16>> { fn locked() -> u8 { Self::choose() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Holder<Mutex<u8>>.aliased", "Holder<Mutex<u16>>.locked"]), [
            "Holder<Mutex<u16>>.locked -> Holder.choose receiver added",
            "Holder<Mutex<u8>>.aliased -> ?choose - added"
        ])
    }

    /// A block's item named like a primitive takes the name in that block only.
    func testABlockItemShadowsAPrimitiveOnlyInItsBlock() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() {} }
        pub trait Choose { fn choose(); }
        fn local() {
            struct u8(str);
            impl Choose for Holder<u8> { fn choose() {} }
            impl Holder<u8> { fn shadowed() { Self::choose() } }
        }
        impl Holder<u8> { fn module_level() { Self::choose() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Holder<u8>.shadowed", "Holder<u8>.module_level"]), [
            "Holder<u8>.module_level -> Holder.choose receiver added",
            "Holder<u8>.shadowed -> ?choose - added"
        ])
    }

    /// A type path that names a module falls back to the primitive of that name, so importing a module under a
    /// primitive's name leaves the primitive type.
    func testAnImportedModuleLeavesThePrimitive() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() {} }
        mod modules {
            use std::sync::atomic as u16;
            use crate::Holder;
            impl Holder<u16> { fn module() { Self::choose() } }
            fn block() {
                use std::collections::hash_map as u32;
                impl Holder<u32> { fn inner() { Self::choose() } }
            }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["modules.Holder<u16>.module", "modules.Holder<u32>.inner"]), [
            "modules.Holder<u16>.module -> Holder.choose receiver added",
            "modules.Holder<u32>.inner -> Holder.choose receiver added"
        ])
    }

    /// `std::primitive` and `core::primitive` name the primitive types themselves, under any name.
    func testAStandardPrimitivePathHasThePrimitivesSize() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() {} }
        pub trait Choose { fn choose(); }
        mod primitives {
            use std::primitive::i64 as u8;
            use core::primitive::str as u32;
            use crate::{Choose, Holder};
            impl Choose for Holder<u32> { fn choose() {} }
            impl Holder<u8> { fn wide() { Self::choose() } }
            impl Holder<u32> { fn text() { Self::choose() } }
            impl Holder<core::primitive::u16> { fn direct() { Self::choose() } }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "primitives.Holder<u8>.wide", "primitives.Holder<u32>.text",
            "primitives.Holder<core::primitive::u16>.direct"
        ]), [
            "primitives.Holder<core::primitive::u16>.direct -> Holder.choose receiver added",
            "primitives.Holder<u32>.text -> primitives.<Holder<u32> as Choose>.choose receiver added",
            "primitives.Holder<u8>.wide -> Holder.choose receiver added"
        ])
    }
}
