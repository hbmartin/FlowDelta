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
}
