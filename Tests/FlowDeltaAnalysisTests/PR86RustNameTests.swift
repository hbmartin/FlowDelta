@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// What a written Rust type or trait name means after PR #86: unprefixed imports of declared modules, standard names
/// that mean the same in every block, primitive spellings that an item or an import shadows, and trailing types whose
/// size the spelling proves.
final class PR86RustNameTests: XCTestCase {
    /// In Rust 2018 an unprefixed import path can start at a module the importing module declares, so `use
    /// store::Store` names the same local trait as `use crate::store::Store`, and an import in a block still stays in
    /// that block.
    func testAnUnprefixedImportOfADeclaredModuleNamesTheLocalTrait() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod store;
        use dep::Other;
        pub struct Mem;
        const _: () = {
            use store::Store;
            impl Store for Mem { fn sibling(&self) -> u8 { 21 } }
            fn inside(m: Mem) -> u8 { m.sibling() }
        };
        fn outside(m: Mem) -> u8 { m.sibling() }
        mod outer {
            mod cache;
            use cache::Cache;
            pub struct Disk;
            impl Cache for Disk { fn load(&self) -> u8 { 31 } }
            fn nested(d: Disk) -> u8 { d.load() }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["inside", "outside", "outer.nested"]), [
            "inside -> <Mem as Store>.sibling receiver added",
            "outer.nested -> outer.<Disk as Cache>.load receiver added",
            "outside -> ?sibling - added"
        ])
    }

    /// A primitive or builtin prelude name that nothing in scope shadows, or a standard module's glob leaves as it
    /// is, means the same in every block, like a keyword, so the same written bound matches across sibling `const _`
    /// blocks.
    func testIdenticalStandardBoundsMatchAcrossSiblingBlocks() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Wrap<T>(T);
        pub trait Run { fn run() -> u8; fn read() -> u8 { 27 } }
        const _: () = { impl<T: Fn(u8) -> u8> Wrap<T> { fn read() -> u8 { 21 } } };
        const _: () = { impl<T: Fn(u8) -> u8> Run for Wrap<T> { fn run() -> u8 { Self::read() } } };
        pub struct Convert<T>(T);
        pub trait Load { fn load() -> u8; fn get() -> u8 { 37 } }
        const _: () = { impl<T: From<u8>> Convert<T> { fn get() -> u8 { 31 } } };
        const _: () = { impl<T: From<u8>> Load for Convert<T> { fn load() -> u8 { Self::get() } } };
        pub struct Ranked<T>(T);
        pub trait Rank { fn rank() -> u8; fn order() -> u8 { 47 } }
        const _: () = { impl<T: for<'a> Fn(&'a mut String)> Ranked<T> { fn order() -> u8 { 41 } } };
        const _: () = { impl<T: for<'a> Fn(&'a mut String)> Rank for Ranked<T> { fn rank() -> u8 { Self::order() } } };
        pub struct Sorted<T>(T);
        pub trait Sort { fn sort() -> u8; fn compare() -> u8 { 57 } }
        const _: () = { impl<T: Fn(&mut String)> Sorted<T> { fn compare() -> u8 { 51 } } };
        const _: () = {
            use std::cmp::*;
            impl<T: Fn(&mut String)> Sort for Sorted<T> { fn sort() -> u8 { Self::compare() } }
        };
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(" as ") }, [
            "<Convert as Load>.load -> Convert.get receiver added",
            "<Ranked as Rank>.rank -> Ranked.order receiver added",
            "<Sorted as Sort>.sort -> Sorted.compare receiver added",
            "<Wrap as Run>.run -> Wrap.read receiver added"
        ])
    }

    /// A block's own item and a dependency's glob can each give a standard name another meaning, so the same text
    /// in a sibling block is not the same bound.
    func testShadowedStandardNamesKeepTheirBlock() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Wrap<T>(T);
        pub trait Run { fn run() -> u8; fn read() -> u8 { 27 } }
        const _: () = {
            pub struct String;
            impl<T: Fn(String)> Wrap<T> { fn read() -> u8 { 21 } }
        };
        const _: () = { impl<T: Fn(String)> Run for Wrap<T> { fn run() -> u8 { Self::read() } } };
        pub struct Glob<T>(T);
        pub trait Load { fn load() -> u8; fn get() -> u8 { 37 } }
        const _: () = {
            use rayon::prelude::*;
            impl<T: Fn(u8) -> u8> Glob<T> { fn get() -> u8 { 31 } }
        };
        const _: () = { impl<T: Fn(u8) -> u8> Load for Glob<T> { fn load() -> u8 { Self::get() } } };
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(" as ") }, [
            "<Glob as Load>.load -> ?get - added",
            "<Wrap as Run>.run -> ?read - added"
        ])
    }

    /// Each sibling block that declares its own item of a standard name has its own type.
    func testSiblingBlocksDeclaringTheSameNameHaveDifferentTypes() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Wrap<T>(T);
        pub trait Run { fn run() -> u8; fn read() -> u8 { 27 } }
        const _: () = {
            pub struct String;
            impl<T: Fn(String)> Wrap<T> { fn read() -> u8 { 21 } }
        };
        const _: () = {
            pub struct String;
            impl<T: Fn(String)> Run for Wrap<T> { fn run() -> u8 { Self::read() } }
        };
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(" as ") }, [
            "<Wrap as Run>.run -> ?read - added"
        ])
    }

    /// A glob of a standard module leaves a builtin prelude type as it is; a dependency's glob could replace it.
    func testAStandardGlobKeepsThePreludeTypeSized() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } }
        mod standard {
            use std::cmp::*;
            use crate::Holder;
            pub struct Named(String);
            impl Holder<Named> { fn named() -> u8 { Self::choose() } }
        }
        mod dependency {
            use rayon::prelude::*;
            use crate::Holder;
            pub struct Named(String);
            impl Holder<Named> { fn named() -> u8 { Self::choose() } }
        }
        """)])
        let callers: Set = ["standard.Holder<Named>.named", "dependency.Holder<Named>.named"]
        XCTAssertEqual(callEdges(in: report, from: callers), [
            "dependency.Holder<Named>.named -> ?choose - added",
            "standard.Holder<Named>.named -> Holder.choose receiver added"
        ])
    }

    /// A primitive spelling names a type when one is declared or imported under that name: a unit struct `str` is
    /// sized, and `u8` imported as an unsized struct is not.
    func testAPrimitiveSpellingCanNameAType() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() {} }
        pub trait Choose { fn choose(); }
        pub struct Unsized([u8]);
        mod unit {
            use crate::Holder;
            pub struct str;
            pub struct Wrap(str);
            impl Holder<Wrap> { fn wrapped() { Self::choose() } }
            impl Holder<str> { fn direct() { Self::choose() } }
        }
        mod shadow {
            use crate::{Choose, Holder, Unsized as u8};
            impl Choose for Holder<u8> { fn choose() {} }
            impl Holder<u8> { fn imported() { Self::choose() } }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "unit.Holder<Wrap>.wrapped", "unit.Holder<str>.direct", "shadow.Holder<u8>.imported"
        ]), [
            "shadow.Holder<u8>.imported -> shadow.<Holder<u8> as Choose>.choose receiver added",
            "unit.Holder<Wrap>.wrapped -> Holder.choose receiver added",
            "unit.Holder<str>.direct -> Holder.choose receiver added"
        ])
    }

    /// A module named like a primitive, such as `std::str` or a local `mod u8`, leaves the primitive type as it is.
    func testAModuleNamedLikeAPrimitiveLeavesTheType() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() {} }
        pub trait Choose { fn choose(); }
        mod modules {
            use std::str;
            use crate::{Choose, Holder};
            mod u8 {}
            impl Choose for Holder<str> { fn choose() {} }
            impl Holder<str> { fn text() { Self::choose() } }
            impl Holder<u8> { fn byte() { Self::choose() } }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["modules.Holder<str>.text", "modules.Holder<u8>.byte"]), [
            "modules.Holder<str>.text -> modules.<Holder<str> as Choose>.choose receiver added",
            "modules.Holder<u8>.byte -> Holder.choose receiver added"
        ])
    }

    /// A function pointer is sized, with or without `unsafe`, an ABI, or a higher-ranked lifetime.
    func testFunctionPointersAreSized() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } }
        pub struct Plain(fn(u8) -> u8);
        pub struct Unsafe(unsafe fn());
        pub struct Foreign(extern "C" fn(u8));
        pub struct Ranked(for<'a> unsafe extern "C" fn(&'a u8) -> &'a u8);
        impl Holder<Plain> { fn plain() -> u8 { Self::choose() } }
        impl Holder<Unsafe> { fn unsafe_pointer() -> u8 { Self::choose() } }
        impl Holder<Foreign> { fn foreign() -> u8 { Self::choose() } }
        impl Holder<Ranked> { fn ranked() -> u8 { Self::choose() } }
        impl Holder<extern fn(u8)> { fn direct() -> u8 { Self::choose() } }
        """)])
        // A caller's name stops at its first parenthesis, so the direct impl's function reads as `Holder<extern fn`.
        XCTAssertEqual(callEdges(to: "choose", of: "Holder", in: report), [
            "Holder<Foreign>.foreign -> Holder.choose receiver added",
            "Holder<Plain>.plain -> Holder.choose receiver added",
            "Holder<Ranked>.ranked -> Holder.choose receiver added",
            "Holder<Unsafe>.unsafe_pointer -> Holder.choose receiver added",
            "Holder<extern fn -> Holder.choose receiver added"
        ])
    }

    /// Standard types such as `PhantomData`, `HashMap` and `Rc` are sized whatever their arguments; `Path` is not.
    func testStandardNominalTypesAreSizedWhateverTheirArguments() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use std::collections::HashMap;
        use std::marker::PhantomData;
        use std::path::Path;
        use std::rc::Rc;
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } }
        impl Holder<PhantomData<str>> { fn marker() -> u8 { Self::choose() } }
        impl Holder<std::marker::PhantomData<[u8]>> { fn full() -> u8 { Self::choose() } }
        impl Holder<HashMap<u8, u8>> { fn table() -> u8 { Self::choose() } }
        impl Holder<Rc<str>> { fn shared() -> u8 { Self::choose() } }
        impl Holder<std::sync::Weak<[u8]>> { fn weak() -> u8 { Self::choose() } }
        impl Holder<Path> { fn path() -> u8 { Self::choose() } }
        """)])
        XCTAssertEqual(callEdges(to: "choose", of: "Holder", in: report), [
            "Holder<HashMap<u8,u8>>.table -> Holder.choose receiver added",
            "Holder<Path>.path -> ?choose - added",
            "Holder<PhantomData<str>>.marker -> Holder.choose receiver added",
            "Holder<Rc<str>>.shared -> Holder.choose receiver added",
            "Holder<std::marker::PhantomData<[u8]>>.full -> Holder.choose receiver added",
            "Holder<std::sync::Weak<[u8]>>.weak -> Holder.choose receiver added"
        ])
    }

    /// `Cell`, `RefCell`, `Mutex` and `RwLock` store their argument inline, so they have its size.
    func testStandardCellsHaveTheirArgumentsSize() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use std::cell::RefCell;
        use std::sync::Mutex;
        pub struct Holder<T: ?Sized>(Box<T>);
        impl<T: Sized> Holder<T> { fn choose() -> u8 { 5 } }
        pub trait Choose { fn choose() -> u8; }
        impl Choose for Holder<Mutex<[u8]>> { fn choose() -> u8 { 9 } }
        impl Holder<Mutex<u8>> { fn sized_lock() -> u8 { Self::choose() } }
        impl Holder<Mutex<[u8]>> { fn unsized_lock() -> u8 { Self::choose() } }
        impl Holder<RefCell<String>> { fn cell() -> u8 { Self::choose() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "Holder<Mutex<u8>>.sized_lock", "Holder<Mutex<[u8]>>.unsized_lock", "Holder<RefCell<String>>.cell"
        ]), [
            "Holder<Mutex<[u8]>>.unsized_lock -> <Holder<Mutex<[u8]>> as Choose>.choose receiver added",
            "Holder<Mutex<u8>>.sized_lock -> Holder.choose receiver added",
            "Holder<RefCell<String>>.cell -> Holder.choose receiver added"
        ])
    }

    /// The edges to `owner`'s function `name`, or to an unresolved callee of that name.
    private func callEdges(to name: String, of owner: String, in report: RevisionFlowDeltaReport) -> [String] {
        callEdges(in: report.callGraph).filter { $0.contains(" -> \(owner).\(name) ") || $0.contains(" -> ?\(name) ") }
    }
}
