@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust resolution after PR #98: extern crate bindings, preludes where code is written, 2015 crate-root aliases and
/// the inclusion of a shared impl that reaches the receiver.
final class PR98RustResolutionTests: XCTestCase, RustResolutionFixtures {
    /// `extern crate dep as external;` binds `external` to the dependency `dep` in every edition, whatever module
    /// named `dep` the crate root declares, so the calls through the alias reach the dependency's `helper`, as Cargo
    /// builds them. A plain `extern crate dep;` in a module binds `dep` there to the dependency too.
    func testAnExternCrateNamesTheDependencyNotARootModule() throws {
        for edition in [2015, 2018] {
            let report = try analyzeRust([
                "dep/src/lib.rs": "pub fn helper() {}\n",
                "pkg/src/lib.rs": """
                extern crate dep as external;
                use external::helper;
                mod dep { pub fn helper() {} }
                fn aliased() { external::helper() }
                fn imported() { helper() }
                mod m {
                    extern crate dep;
                    fn plain() { dep::helper() }
                }
                """
            ], editions: ["pkg/src": edition])
            let edges = callEdges(in: report, from: ["aliased", "imported", "m.plain"])
            let expected = ["aliased", "imported", "m.plain"].map { "\($0) -> helper direct added" }
            XCTAssertEqual(edges, expected, "\(edition)")
        }
    }

    /// `external::LEN` names the dependency's `LEN` through `extern crate dep as external;` in every edition,
    /// whatever `LEN` the crate root's `mod dep` declares, so `[u8; external::LEN]` has the dependency's length and
    /// selects the impl for `[u8; 4]`, as Cargo builds it.
    func testAnExternCrateAliasNamesTheDependencysArrayLength() throws {
        for edition in [2015, 2018] {
            let report = try analyzeRust([
                "dep/src/lib.rs": "pub const LEN: usize = 4;\n",
                "pkg/src/lib.rs": """
                extern crate dep as external;
                mod dep { pub const LEN: usize = 2; }
                pub struct Holder<T>(T);
                pub trait Shop { type Out; }
                pub struct Two;
                pub struct Four;
                impl Two { pub fn load() -> usize { 2 } }
                impl Four { pub fn load() -> usize { 4 } }
                impl Shop for Holder<[u8; 2]> { type Out = Two; }
                impl Shop for Holder<[u8; 4]> { type Out = Four; }
                pub fn run() -> usize { <Holder<[u8; external::LEN]> as Shop>::Out::load() }
                """
            ], editions: ["pkg/src": edition])
            XCTAssertEqual(callEdges(in: report, from: ["run"]), ["run -> Four.load receiver added"], "\(edition)")
        }
    }

    /// `extern crate dep as external;` binds the dependency, never what a Rust 2015 crate root binds to `dep`, here
    /// its trait `Fetch` through `pub use Fetch as dep;`. So neither the binding in `m` nor the glob of `m` that
    /// `m::inner` reads brings `Fetch` into scope, and `x.fetch()` reaches the inherent `fetch` that borrows rather
    /// than the trait's by-value one, as rustc picks. `use external::Fetch;` brings in the dependency's `Fetch`,
    /// whatever `Fetch` the root's `mod dep` declares, so there the by-value `fetch` comes first.
    func testAnExternCrateBindingNamesNoTraitThatTheRootNamesLikeTheCrate() throws {
        for edition in [2015, 2018] {
            let report = try analyzeRust([
                "dep/src/lib.rs": "pub trait Fetch { fn fetch(self); }\n",
                "pkg/src/lib.rs": """
                pub trait Fetch { fn fetch(self); }
                pub use Fetch as dep;
                pub struct Token;
                impl Token { pub fn fetch(&self) {} }
                impl Fetch for Token { fn fetch(self) {} }
                mod m {
                    extern crate dep as external;
                    fn run(x: super::Token) { x.fetch() }
                    mod inner {
                        use super::*;
                        fn globbed(x: super::super::Token) { x.fetch() }
                    }
                }
                """,
                "app/src/lib.rs": """
                extern crate dep as external;
                use external::Fetch;
                mod dep { pub trait Fetch { fn fetch(self); } }
                pub struct Item;
                impl Item { pub fn fetch(&self) {} }
                impl Fetch for Item { fn fetch(self) {} }
                fn imported(x: Item) { x.fetch() }
                """
            ], editions: ["pkg/src": edition, "app/src": edition])
            let edges = callEdges(in: report, from: ["m.run", "m.inner.globbed", "imported"])
            let expected = [
                "imported -> <Item as Fetch>.fetch receiver added",
                "m.inner.globbed -> Token.fetch receiver added",
                "m.run -> Token.fetch receiver added"
            ]
            XCTAssertEqual(edges, expected, "\(edition)")
        }
    }

    /// `extern crate dep as u32;` binds `u32` to a crate, a module, which leaves the primitive in every edition, so
    /// `Holder<u32>` is sized and the call reaches the inherent `choose`, as rustc does. What a Rust 2015 crate root
    /// declares as `dep`, here an unsized struct, is not what the binding names, whether the crate is outside the
    /// analysis or, for the binding in a block, analyzed.
    func testAnExternCrateUnderAPrimitivesNameLeavesThePrimitive() throws {
        for edition in [2015, 2018] {
            let report = try analyzeRust([
                "dep/src/lib.rs": "pub fn helper() {}\n",
                "pkg/src/lib.rs": """
                pub struct Holder<T: ?Sized>(Box<T>);
                impl<T: ?Sized> Holder<T> { fn choose() where T: Sized {} }
                pub trait Choose { fn choose(); }
                pub struct dep(str);
                pub struct unanalyzed(str);
                mod deps {
                    extern crate unanalyzed as u32;
                    use super::{Choose, Holder};
                    impl Choose for Holder<u32> { fn choose() {} }
                    impl Holder<u32> { fn root() { Self::choose() } }
                    fn block() {
                        extern crate dep as u16;
                        impl Choose for Holder<u16> { fn choose() {} }
                        impl Holder<u16> { fn inner() { Self::choose() } }
                    }
                }
                """
            ], editions: ["pkg/src": edition])
            let edges = callEdges(in: report, from: ["deps.Holder<u32>.root", "deps.Holder<u16>.inner"])
            let expected = ["deps.Holder<u16>.inner", "deps.Holder<u32>.root"]
                .map { "\($0) -> Holder.choose receiver added" }
            XCTAssertEqual(edges, expected, "\(edition)")
        }
    }

    /// Code in a file compiles only where that file is the module, so a file that marks its own top with
    /// `#![no_implicit_prelude]`, or that only marked items bring in, has no implicit prelude whatever an inline
    /// alternate of the module says, and the call reaches the local `Dup::clone`, as Cargo builds it. Code in an
    /// unmarked file that an unmarked item brings in keeps the prelude however a marked inline alternate reads, so
    /// `Clone::clone` and `Dup::clone` both apply and the call has no single target.
    func testCodeInAFileKeepsThatFilesPreludeMarker() throws {
        let marked = [
            [
                "src/lib.rs": "#[cfg(unix)]\nmod m;\n#[cfg(not(unix))]\nmod m {}",
                "src/m.rs": "#![no_implicit_prelude]\n\(Self.dupBody)"
            ],
            [
                "src/lib.rs": "#[cfg(unix)]\n#[no_implicit_prelude]\nmod m;\n#[cfg(not(unix))]\nmod m {}",
                "src/m.rs": Self.dupBody
            ]
        ]
        for files in marked {
            let edges = try cloneEdges(files, from: "copy")
            XCTAssertEqual(edges, ["copy -> <Token as Dup>.clone receiver added"], "\(files)")
        }
        let unmarked = [
            "src/lib.rs": "#[cfg(unix)]\nmod m;\n#[cfg(not(unix))]\n#[no_implicit_prelude]\nmod m {}",
            "src/m.rs": Self.dupBody
        ]
        XCTAssertEqual(try cloneEdges(unmarked, from: "copy"), ["copy -> ?clone - added"])
    }

    /// Code in an inline body compiles only where that body is the module, so the body's own marker decides its
    /// prelude, whatever the file of a bodiless alternate says: the marked body reaches `Dup::clone` and the unmarked
    /// one has no single target.
    func testCodeInAnInlineBodyKeepsThatBodysPreludeMarker() throws {
        let marked = [
            "src/lib.rs": "#[cfg(unix)]\nmod m {\n#![no_implicit_prelude]\n\(Self.dupBody)\n}\n#[cfg(not(unix))]\nmod m;",
            "src/m.rs": "#![cfg(not(unix))]"
        ]
        XCTAssertEqual(try cloneEdges(marked, from: "m.copy"), ["m.copy -> m.<Token as Dup>.clone receiver added"])
        let unmarked = [
            "src/lib.rs": "#[cfg(unix)]\nmod m {\n\(Self.dupBody)\n}\n#[cfg(not(unix))]\nmod m;",
            "src/m.rs": "#![cfg(not(unix))]\n#![no_implicit_prelude]"
        ]
        XCTAssertEqual(try cloneEdges(unmarked, from: "m.copy"), ["m.copy -> ?clone - added"])
    }

    /// In Rust 2015 `::dep` starts at the crate root, where `pub use crate::real as dep;` binds `dep` to the local
    /// module, so `use ::dep::helper` and `use ::dep::*` bind its `helper` and not the dependency's. From 2018 on
    /// `::dep` names the dependency.
    func testA2015ImportThroughARootAliasStartsAtTheCrateRoot() throws {
        let expected = [
            2015: ["a.named -> real.helper direct added", "b.globbed -> real.helper direct added"],
            2018: ["a.named -> helper direct added", "b.globbed -> helper direct added"]
        ]
        for (edition, edges) in expected {
            let report = try analyzeRust([
                "dep/src/lib.rs": "pub fn helper() {}\n",
                "pkg/src/lib.rs": """
                pub use crate::real as dep;
                mod real { pub fn helper() {} }
                mod a {
                    use ::dep::helper;
                    fn named() { helper() }
                }
                mod b {
                    use ::dep::*;
                    fn globbed() { helper() }
                }
                """
            ], editions: ["pkg/src": edition])
            XCTAssertEqual(callEdges(in: report, from: ["a.named", "b.globbed"]), edges, "\(edition)")
        }
    }

    /// The crate root sees its own private imports, so `crate::dep` and, in Rust 2015, `::dep` read at the root
    /// reach the module that its private `use crate::real as dep;` binds. From 2018 on `::dep` names the dependency.
    func testTheCrateRootSeesItsOwnPrivateAlias() throws {
        let expected = [
            2015: ["absolute -> real.helper direct added", "relative -> real.helper direct added"],
            2018: ["absolute -> helper direct added", "relative -> real.helper direct added"]
        ]
        for (edition, edges) in expected {
            let report = try analyzeRust([
                "dep/src/lib.rs": "pub fn helper() {}\n",
                "pkg/src/lib.rs": """
                use crate::real as dep;
                mod real { pub fn helper() {} }
                fn absolute() { ::dep::helper() }
                fn relative() { crate::dep::helper() }
                """
            ], editions: ["pkg/src": edition])
            XCTAssertEqual(callEdges(in: report, from: ["absolute", "relative"]), edges, "\(edition)")
        }
    }

    /// A binary includes one file as two modules by `#[path]`. In the first, `super::other::Token` names its
    /// library's type and `super::Trait` the binary's `Fetch`, which is in scope at the call; in the second, both
    /// name other items. The first inclusion's by-value `fetch` reaches the library's type before its inherent `fetch`
    /// that borrows, as Cargo builds it, whatever trait the second inclusion implements.
    func testTheInclusionThatReachesTheReceiverDecidesTheTraitInScope() throws {
        let report = try analyzeMembers([
            ("pkg/src/lib.rs", .rust, "", """
            pub mod other {
                pub struct Token;
                impl Token { pub fn fetch(&self) {} }
            }
            """),
            ("pkg/src/main.rs", .rust, "", """
            mod a;
            mod b;
            pub trait Fetch { fn fetch(self); }
            fn run(x: pkg::other::Token) { x.fetch() }
            fn main() {}
            """),
            ("pkg/src/a.rs", .rust, "", """
            pub mod other { pub use pkg::other::Token; }
            pub use crate::Fetch as Trait;
            #[path = "shared.rs"]
            mod imp;
            """),
            ("pkg/src/b.rs", .rust, "", """
            pub mod other { pub struct Token; }
            pub trait Trait { fn fetch(self); }
            #[path = "shared.rs"]
            mod imp;
            """),
            ("pkg/src/shared.rs", .rust, "", """
            impl super::Trait for super::other::Token { fn fetch(self) {} }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), ["run -> <Token as super::Trait>.fetch receiver added"])
    }

    /// A module body that declares a local `Dup` with a `clone` that borrows, implements it for the root's `Token`,
    /// which implements `Clone` too, and calls `clone` on a `Token`.
    private static let dupBody = """
    use crate::Token;
    trait Dup { fn clone(&self) -> Token; }
    impl Dup for Token { fn clone(&self) -> Token { Token } }
    fn copy(x: Token) -> Token { x.clone() }
    """
}
