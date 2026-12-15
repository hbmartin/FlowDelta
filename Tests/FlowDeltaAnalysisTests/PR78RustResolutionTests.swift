@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust projections, imports, trait visibility and call results after PR #78.
final class PR78RustResolutionTests: XCTestCase {
    /// `String`, references, tuples, slices and arrays name the same type in any module, while a local `String`
    /// shadows the prelude's and differing element types, lengths or mutability stay distinct.
    func testProjectionArgumentsCompareStandardAndStructuralTypesAcrossModules() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T>(T);
        pub struct Pair<A, B>(A, B);
        pub struct Ref<'a>(&'a u8);
        pub trait Shop { type Out; }
        pub trait Repeat { type Out; }
        pub struct Strings;
        pub struct Texts;
        pub struct Tuples;
        pub struct Lefts;
        pub struct Rights;
        pub struct Arrays;
        pub struct Slices;
        pub struct Units;
        pub struct Refs;
        pub struct Same;
        impl Strings { pub fn load() {} }
        impl Texts { pub fn load() {} }
        impl Tuples { pub fn load() {} }
        impl Lefts { pub fn load() {} }
        impl Rights { pub fn load() {} }
        impl Arrays { pub fn load() {} }
        impl Slices { pub fn load() {} }
        impl Units { pub fn load() {} }
        impl Refs { pub fn load() {} }
        impl Same { pub fn load() {} }
        mod left { pub struct Item; }
        mod right { pub struct Item; }
        mod shadow { pub struct String; }
        mod defs {
            use crate::*;
            impl Shop for Holder<String> { type Out = Strings; }
            impl Shop for Holder<&'static str> { type Out = Texts; }
            impl Shop for Holder<(u8, u8)> { type Out = Tuples; }
            impl Shop for Holder<(crate::left::Item, u8)> { type Out = Lefts; }
            impl Shop for Holder<(crate::right::Item, u8)> { type Out = Rights; }
            impl Shop for Holder<[u8; 4]> { type Out = Arrays; }
            impl Shop for Holder<&'static [u16]> { type Out = Slices; }
            impl Shop for Holder<()> { type Out = Units; }
            impl<'a> Shop for Holder<Ref<'a>> { type Out = Refs; }
            impl<T> Repeat for Pair<T, T> { type Out = Same; }
        }
        mod reader {
            use crate::{Holder, Pair, Ref, Repeat, Shop};
            use crate::right::Item;
            fn string() { <Holder<String> as Shop>::Out::load(); }
            fn qualified() { <Holder<std::string::String> as Shop>::Out::load(); }
            fn text() { <Holder<&str> as Shop>::Out::load(); }
            fn tuple() { <Holder<(u8, u8)> as Shop>::Out::load(); }
            fn nested() { <Holder<(Item, u8)> as Shop>::Out::load(); }
            fn array() { <Holder<[u8; 4]> as Shop>::Out::load(); }
            fn slice() { <Holder<&'static [u16]> as Shop>::Out::load(); }
            fn unit() { <Holder<()> as Shop>::Out::load(); }
            fn lifetime() { <Holder<Ref<'static>> as Shop>::Out::load(); }
            fn vectors() { <Pair<Vec<u8>, Vec<u8>> as Repeat>::Out::load(); }
            fn tuples() { <Pair<(u8, &str), (u8, &'static str)> as Repeat>::Out::load(); }
            fn mutable() { <Holder<&mut str> as Shop>::Out::load(); }
            fn longer() { <Holder<[u8; 8]> as Shop>::Out::load(); }
            fn wider() { <Holder<(u8, u8, u8)> as Shop>::Out::load(); }
            fn sliced() { <Holder<&'static [u8]> as Shop>::Out::load(); }
            fn mixed() { <Pair<Vec<u8>, Vec<u16>> as Repeat>::Out::load(); }
        }
        mod shadowed {
            use crate::{Holder, Shop};
            use crate::shadow::String;
            fn local() { <Holder<String> as Shop>::Out::load(); }
        }
        """)])
        let edges = callEdges(in: report.callGraph).filter { $0.hasPrefix("reader.") || $0.hasPrefix("shadowed.") }
        XCTAssertEqual(edges, [
            "reader.array -> Arrays.load receiver added",
            "reader.lifetime -> Refs.load receiver added",
            "reader.longer -> ?load - added",
            "reader.mixed -> ?load - added",
            "reader.mutable -> ?load - added",
            "reader.nested -> Rights.load receiver added",
            "reader.qualified -> Strings.load receiver added",
            "reader.slice -> Slices.load receiver added",
            "reader.sliced -> ?load - added",
            "reader.string -> Strings.load receiver added",
            "reader.text -> Texts.load receiver added",
            "reader.tuple -> Tuples.load receiver added",
            "reader.tuples -> Same.load receiver added",
            "reader.unit -> Units.load receiver added",
            "reader.vectors -> Same.load receiver added",
            "reader.wider -> ?load - added",
            "shadowed.local -> ?load - added"
        ])
    }

    /// `use super::*` also reads the parent's private imports and globs, as each module on the way is an ancestor
    /// of the reader and of the module whose glob led there, so types, traits and renamed traits resolve in test
    /// modules. A glob of a module that is not an ancestor reads only what that module exports.
    func testParentGlobsReadTheParentsPrivateImports() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod cart {
            pub struct Cart;
            impl Cart { pub fn new() -> Self { Cart } pub fn total(&self) {} }
        }
        mod traits {
            pub trait Shop { fn checkout(&self); }
            pub trait Action { fn stash(&self); }
        }
        impl traits::Shop for cart::Cart { fn checkout(&self) {} }
        impl traits::Action for cart::Cart { fn stash(&self) {} }
        use cart::Cart;
        use traits::Shop;
        use traits::Action as Act;
        mod tests {
            use super::*;
            fn typed() { let cart = Cart::new(); cart.total(); }
            fn in_scope(cart: Cart) { cart.checkout(); }
            fn renamed(cart: Cart) { cart.stash(); }
            fn qualified() { super::Cart::new(); }
            mod deeper {
                use super::*;
                fn chained() { Cart::new().total(); }
                fn traits(cart: Cart) { cart.checkout(); cart.stash(); }
            }
        }
        mod sibling {
            use crate::tests::*;
            fn blocked() { Cart::new(); }
            fn hidden(cart: crate::cart::Cart) { cart.checkout(); cart.stash(); }
        }
        mod outer {
            use self::inner::*;
            pub mod inner {
                use crate::cart::Cart;
                pub mod leaf {
                    use crate::outer::*;
                    fn forwarded() { Cart::new(); }
                }
            }
        }
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { !$0.hasPrefix("<") }, [
            "outer.inner.leaf.forwarded -> ?new - added",
            "sibling.blocked -> ?new - added",
            "sibling.hidden -> ?checkout - added",
            "sibling.hidden -> ?stash - added",
            "tests.deeper.chained -> cart.Cart.new receiver added",
            "tests.deeper.chained -> cart.Cart.total receiver added",
            "tests.deeper.traits -> <Cart as traits::Action>.stash receiver added",
            "tests.deeper.traits -> <Cart as traits::Shop>.checkout receiver added",
            "tests.in_scope -> <Cart as traits::Shop>.checkout receiver added",
            "tests.qualified -> cart.Cart.new receiver added",
            "tests.renamed -> <Cart as traits::Action>.stash receiver added",
            "tests.typed -> cart.Cart.new receiver added",
            "tests.typed -> cart.Cart.total receiver added"
        ])
    }

    /// A trait from a crate outside the analyzed files keeps its written path as its identity, so a caller that
    /// imports it, under any name, calls the impl, and one that imports nothing or another crate's trait does not.
    /// A crate's root can re-export a trait the impl names deeper, so importing the crate's trait of that name calls
    /// it too.
    func testExternalTraitsAreInScopeWhereTheCallerImportsThem() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod model {
            pub struct Cart;
            impl serde::Serialize for Cart { fn serialize(&self) {} }
            pub fn inside(cart: Cart) { cart.serialize(); }
        }
        pub mod api {
            use crate::model::Cart;
            use serde::Serialize;
            fn imported(cart: Cart) { cart.serialize(); }
        }
        pub mod renamed {
            use crate::model::Cart;
            use serde::Serialize as Ser;
            fn aliased(cart: Cart) { cart.serialize(); }
        }
        pub mod anonymous {
            use crate::model::Cart;
            use ::serde::Serialize as _;
            fn unnamed(cart: Cart) { cart.serialize(); }
        }
        pub mod plain {
            use crate::model::Cart;
            fn missing(cart: Cart) { cart.serialize(); }
        }
        pub mod foreign {
            use crate::model::Cart;
            use erased::Serialize;
            fn other(cart: Cart) { cart.serialize(); }
        }
        pub mod reexported {
            use serde::Serialize;
            pub struct Order;
            impl serde::ser::Serialize for Order { fn serialize(&self) {} }
            fn inside(order: Order) { order.serialize(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(".serialize ") || $0.contains("?") }, [
            "anonymous.unnamed -> model.<Cart as serde::Serialize>.serialize receiver added",
            "api.imported -> model.<Cart as serde::Serialize>.serialize receiver added",
            "foreign.other -> ?serialize - added",
            "model.inside -> ?serialize - added",
            "plain.missing -> ?serialize - added",
            "reexported.inside -> reexported.<Order as serde::ser::Serialize>.serialize receiver added",
            "renamed.aliased -> model.<Cart as serde::Serialize>.serialize receiver added"
        ])
    }

    /// A glob of a standard module brings in its traits, and `std::io::prelude::*` its prelude's, while another
    /// module's glob does not. A dependency's prelude glob brings in its crate's traits, but not another crate's.
    func testExternalGlobsBringTheirTraitsIntoScope() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod source {
            use std::io;
            pub struct Source;
            impl io::Read for Source { fn read(&self) {} }
        }
        pub mod feed {
            pub struct Feed;
            impl futures::Stream for Feed { fn poll_next(&self) {} }
        }
        pub mod prelude_glob {
            use crate::source::Source;
            use std::io::prelude::*;
            fn reads(source: Source) { source.read(); }
        }
        pub mod module_glob {
            use crate::source::Source;
            use std::io::*;
            fn reads(source: Source) { source.read(); }
        }
        pub mod other_glob {
            use crate::source::Source;
            use std::fmt::*;
            fn reads(source: Source) { source.read(); }
        }
        pub mod crate_glob {
            use crate::feed::Feed;
            use futures::prelude::*;
            fn polls(feed: Feed) { feed.poll_next(); }
        }
        pub mod other_crate_glob {
            use crate::feed::Feed;
            use tokio::prelude::*;
            fn polls(feed: Feed) { feed.poll_next(); }
        }
        pub mod local_glob {
            use crate::feed::Feed;
            mod futures {}
            use self::futures::*;
            fn polls(feed: Feed) { feed.poll_next(); }
        }
        pub mod missing_glob {
            use crate::feed::Feed;
            use crate::absent::*;
            fn polls(feed: Feed) { feed.poll_next(); }
        }
        pub mod forwarded {
            pub use futures::prelude::*;
        }
        pub mod forwarded_glob {
            use crate::feed::Feed;
            use crate::forwarded::*;
            fn polls(feed: Feed) { feed.poll_next(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains("glob.") }, [
            "crate_glob.polls -> feed.<Feed as futures::Stream>.poll_next receiver added",
            "forwarded_glob.polls -> feed.<Feed as futures::Stream>.poll_next receiver added",
            "local_glob.polls -> ?poll_next - added",
            "missing_glob.polls -> ?poll_next - added",
            "module_glob.reads -> source.<Source as io::Read>.read receiver added",
            "other_crate_glob.polls -> ?poll_next - added",
            "other_glob.reads -> ?read - added",
            "prelude_glob.reads -> source.<Source as io::Read>.read receiver added"
        ])
    }

    /// Two `#[cfg]` declarations of one type in one file are one type, so calls on what its constructors return
    /// resolve, while two files declaring a type at one path stay apart.
    func testConfigurationTwinsInOneFileAgreeOnTheirResults() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        #[cfg(unix)]
        pub struct Handle;
        #[cfg(not(unix))]
        pub struct Handle;
        impl Handle {
            pub fn new() -> Self { Handle }
            pub fn open() -> Handle { Handle }
            pub fn close(&self) {}
        }
        fn fresh() { Handle::new().close(); }
        fn opened() { Handle::open().close(); }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["fresh", "opened"]), [
            "fresh -> Handle.close receiver added",
            "fresh -> Handle.new receiver added",
            "opened -> Handle.close receiver added",
            "opened -> Handle.open receiver added"
        ])
        let shared = try analyzeMembers([
            ("app/src/lib.rs", .rust, "", "pub mod api;\npub struct Handle;\nimpl Handle { pub fn close(&self) {} }\n"),
            ("app/src/main.rs", .rust, "", "mod api;\npub struct Handle;\nimpl Handle { pub fn close(&self) {} }\n"),
            ("app/src/api.rs", .rust, "", """
            pub struct Factory;
            impl Factory { pub fn open() -> crate::Handle { crate::Handle } }
            fn reopen() { Factory::open().close(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: shared, from: ["reopen"]), [
            "reopen -> ?close - added", "reopen -> Factory.open receiver added"
        ])
    }

    func testArrayProjectionLengthsUseTheirDeclaringScope() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Holder<T>(T);
        pub trait Shop { type Out; }
        pub struct Two;
        pub struct Four;
        impl Two { pub fn load() -> usize { 2 } }
        impl Four { pub fn load() -> usize { 4 } }
        mod defs {
            use crate::{Four, Holder, Shop, Two};
            const N: usize = 2;
            impl Shop for Holder<[u8; N]> { type Out = Two; }
            impl Shop for Holder<[u8; 4]> { type Out = Four; }
        }
        mod reader {
            use crate::{Holder, Shop};
            const N: usize = 0x4_usize;
            pub fn run() -> usize { <Holder<[u8; N]> as Shop>::Out::load() }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["reader.run"]), ["reader.run -> Four.load receiver added"])
    }

    func testParentGlobsRespectFunctionAndStaticShadowing() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod helpers { pub fn load() {} }
        mod with_function {
            use crate::helpers::*;
            fn load() {}
            pub mod child { use super::*; pub fn run() { load(); } }
        }
        mod with_static {
            use crate::helpers::*;
            fn chosen() {}
            static load: fn() = chosen;
            pub mod child { use super::*; pub fn run() { load(); } }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["with_function.child.run", "with_static.child.run"]), [
            "with_function.child.run -> with_function.load direct added",
            "with_static.child.run -> ?load - added"
        ])
    }

    func testDependencyGlobCannotBringInTraitsFromAnotherModule() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Ticket;
        pub trait Primary { fn render(&self); }
        impl Primary for Ticket { fn render(&self) {} }
        impl dep::extension::Alternate for Ticket { fn render(&self) {} }
        mod caller {
            use super::{Primary, Ticket};
            use dep::geometry::*;
            pub fn run(ticket: &Ticket) { ticket.render(); }
        }
        mod exact {
            use super::Ticket;
            use dep::extension::*;
            pub fn run(ticket: &Ticket) { ticket.render(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["caller.run", "exact.run"]), [
            "caller.run -> <Ticket as Primary>.render receiver added",
            "exact.run -> <Ticket as dep::extension::Alternate>.render receiver added"
        ])
    }

    func testStandardTraitVisibilityAndAParentsPrivateNamedImport() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Item;
        impl Item { pub fn write(&self, _: &[u8]) {} }
        impl std::io::Write for Item {
            fn write(&mut self, data: &[u8]) -> std::io::Result<usize> { Ok(data.len()) }
            fn flush(&mut self) -> std::io::Result<()> { Ok(()) }
        }
        pub fn inherent(item: &mut Item) { item.write(b"x"); }
        mod parent {
            use crate::Item;
            use std::io::Write;
            pub mod child {
                use super::*;
                pub fn write(item: &mut Item) { let _ = item.flush(); }
            }
        }
        mod sibling {
            use crate::Item;
            use crate::parent::*;
            pub fn hidden(item: &mut Item) { let _ = item.flush(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["inherent", "parent.child.write", "sibling.hidden"]), [
            "inherent -> Item.write receiver added",
            "parent.child.write -> <Item as std::io::Write>.flush receiver added",
            "sibling.hidden -> ?flush - added"
        ])
    }

    /// The scopes a bare function call reads through a glob follow the same rule: the parent's private imports and
    /// globs are visible to its descendants, under the name each import binds, and to no other module.
    func testGlobbedFunctionScopesReadTheParentsPrivateImports() {
        let index = RustModules.Index(snapshots: [SourceSnapshot(
            path: "src/lib.rs", revision: RevisionIdentity("target"), language: .rust, text: """
            mod helpers { pub fn setup() {} pub fn other() {} }
            use helpers::setup;
            use helpers::other as renamed;
            mod tests { use super::*; mod deeper { use super::*; } }
            mod sibling { use crate::tests::*; }
            """
        )])
        func module(_ path: String...) -> RustModules.Module {
            .init(crate: "src/lib.rs", path: path)
        }
        XCTAssertEqual(index.globbedRustScopes(named: "setup", in: [module()], reader: module("tests")), [
            "setup": [module("helpers")]
        ])
        XCTAssertEqual(index.globbedRustScopes(named: "renamed", in: [module()], reader: module("tests")), [
            "other": [module("helpers")]
        ])
        XCTAssertEqual(
            index.globbedRustScopes(named: "setup", in: [module("tests")], reader: module("tests", "deeper")),
            ["setup": [module("helpers")]]
        )
        XCTAssertTrue(index.globbedRustScopes(named: "setup", in: [module("tests")], reader: module("sibling")).isEmpty)
    }

    /// A bare call through `use super::*` reaches a function the parent imports privately, under a rename too, and
    /// so does one through a second glob below it, while a sibling's glob of the child does not.
    func testBareCallsThroughAParentGlobReadItsPrivateImports() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod helpers { pub fn setup() {} pub fn other() {} }
        use helpers::setup;
        use helpers::other as renamed;
        mod tests {
            use super::*;
            fn direct() { setup(); renamed(); }
            mod deeper {
                use super::*;
                fn chained() { setup(); }
            }
        }
        mod sibling {
            use crate::tests::*;
            fn blocked() { setup(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph), [
            "sibling.blocked -> ?setup - added",
            "tests.deeper.chained -> helpers.setup direct added",
            "tests.direct -> helpers.other direct added",
            "tests.direct -> helpers.setup direct added"
        ])
    }
}
