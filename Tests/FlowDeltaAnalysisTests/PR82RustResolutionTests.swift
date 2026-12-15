@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust trait identities after PR #82: dependency globs and the builtin prelude, traits without an identity, files
/// that several crates compile, and dependency re-exports.
final class PR82RustResolutionTests: XCTestCase {
    /// A glob of a dependency the tables do not describe leaves the builtin prelude's traits as they are, so a dot
    /// call reaches across files in both directions.
    func testAnUnknownDependencyGlobKeepsThePreludeTraitsStandard() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "mod a;\nmod b;\n"),
            ("src/a.rs", .rust, "", """
            use rayon::prelude::*;
            use crate::b::Token;
            pub struct Counter;
            impl Iterator for Counter { type Item = u8; fn next(&mut self) -> Option<u8> { None } }
            fn copy(t: Token) -> Token { t.clone() }
            """),
            ("src/b.rs", .rust, "", """
            use crate::a::Counter;
            pub struct Token;
            impl Clone for Token { fn clone(&self) -> Self { Token } }
            fn drain(mut c: Counter) { c.next(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["drain", "copy"]), [
            "copy -> <Token as Clone>.clone receiver added",
            "drain -> <Counter as Iterator>.next receiver added"
        ])
    }

    /// A builtin bound under such a glob is the same requirement as the bound another file writes.
    func testAPreludeBoundUnderAnUnknownDependencyGlobMatchesAcrossFiles() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "mod a;\nmod b;\npub trait Run { fn run(); }\n"),
            ("src/a.rs", .rust, "", """
            use rayon::prelude::*;
            pub struct Pick<T>(pub T);
            impl<T: Clone> Pick<T> { pub(crate) fn p_helper() {} }
            """),
            ("src/b.rs", .rust, "", """
            use crate::a::Pick;
            use crate::Run;
            impl<T: Clone> Run for Pick<T> { fn run() { Self::p_helper(); } }
            """)
        ])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains("p_helper") }, [
            "<Pick as Run>.run -> Pick.p_helper receiver added"
        ])
    }

    /// A trait with no identity, such as a crate path into a file that is not analyzed, still compiles in the impl's
    /// own module when the impl names it in one segment, so that module can call it. Another module cannot.
    func testATraitWithoutAnIdentityIsCallableInTheImplsModule() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "mod store;\nmod mem;\nmod other;\n"),
            ("src/mem.rs", .rust, "", """
            use crate::store::Store;
            pub struct Mem;
            impl Store for Mem { fn get(&self) -> u8 { 1 } }
            fn run(m: Mem) -> u8 { m.get() }
            """),
            ("src/other.rs", .rust, "", """
            use crate::mem::Mem;
            use crate::store::Store;
            fn fetch(m: Mem) -> u8 { m.get() }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run", "fetch"]), [
            "fetch -> ?get - added",
            "run -> <Mem as Store>.get receiver added"
        ])
    }

    /// A file that a library and a binary both compile implements each crate's trait. A caller in a third crate
    /// that imports the library's trait can call the impl; one that imports neither cannot.
    func testACallerInAnotherCrateNeedsOnlyOneCompiledImplsTrait() throws {
        let report = try analyzeMembers([
            ("mylib/src/lib.rs", .rust, "", "pub mod shared;\npub mod traits;\n"),
            ("mylib/src/main.rs", .rust, "", "mod shared;\nmod traits;\nfn main() {}\n"),
            ("mylib/src/traits.rs", .rust, "", "pub trait Measure { fn measure(&self) -> u8; }\n"),
            ("mylib/src/shared.rs", .rust, "", """
            use crate::traits;
            pub struct Gauge;
            impl traits::Measure for Gauge { fn measure(&self) -> u8 { 1 } }
            """),
            ("mylib/tests/it.rs", .rust, "", """
            use mylib::shared::Gauge;
            use mylib::traits::Measure;
            fn check(g: Gauge) -> u8 { g.measure() }
            """),
            ("mylib/tests/other.rs", .rust, "", """
            use mylib::shared::Gauge;
            fn unrelated(g: Gauge) -> u8 { g.measure() }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["check", "unrelated"]), [
            "check -> <Gauge as traits::Measure>.measure receiver added",
            "unrelated -> ?measure - added"
        ])
    }

    /// The futures prelude names its I/O traits and brings its extension traits in anonymously, and its `Future`,
    /// like the one at the crate's root, is core's.
    func testTheFuturesPreludeBringsInItsWholeSurface() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod conn {
            pub struct Conn;
            impl futures::io::AsyncWrite for Conn { fn poll_write(&self) {} }
            impl futures::stream::TryStreamExt for Conn { fn try_next(&self) {} }
            pub struct Job;
            impl std::future::Future for Job { fn poll(&self) {} }
            pub struct Task;
            impl futures::Future for Task { fn poll(&self) {} }
        }
        pub mod user {
            use crate::conn::{Conn, Job};
            use futures::prelude::*;
            fn go(c: Conn) { c.poll_write(); c.try_next(); }
            fn wait(j: Job) { j.poll(); }
        }
        pub mod std_user {
            use crate::conn::Task;
            use std::future::Future;
            fn wait(t: Task) { t.poll(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { !$0.hasPrefix("conn.") }, [
            "std_user.wait -> conn.<Task as futures::Future>.poll receiver added",
            "user.go -> conn.<Conn as futures::io::AsyncWrite>.poll_write receiver added",
            "user.go -> conn.<Conn as futures::stream::TryStreamExt>.try_next receiver added",
            "user.wait -> conn.<Job as std::future::Future>.poll receiver added"
        ])
    }

    /// serde's root re-exports `Deserialize` from `serde::de`, and a glob of the futures root names its traits.
    func testDependencyRootReexportsNameTheDeclaredTraits() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod model {
            pub struct Order;
            impl serde::de::Deserialize for Order { fn deserialize(&self) {} }
        }
        pub mod feed {
            use futures::*;
            pub struct Feed;
            impl Stream for Feed { fn poll_next(&self) {} }
        }
        pub mod user {
            use crate::feed::Feed;
            use crate::model::Order;
            use futures::stream::Stream;
            use serde::Deserialize;
            fn load(order: Order) { order.deserialize(); }
            fn pull(feed: Feed) { feed.poll_next(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["user.load", "user.pull"]), [
            "user.load -> model.<Order as serde::de::Deserialize>.deserialize receiver added",
            "user.pull -> feed.<Feed as Stream>.poll_next receiver added"
        ])
    }

    /// `Unpin` is in the builtin prelude, so a bound written bare and one written by its path are one requirement.
    func testUnpinIsAPreludeTrait() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Run { fn run(); }
        pub struct Pick<T>(T);
        impl<T: Unpin> Pick<T> { fn p_helper() {} }
        impl<T: std::marker::Unpin> Run for Pick<T> { fn run() { Self::p_helper(); } }
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains("p_helper") }, [
            "<Pick as Run>.run -> Pick.p_helper receiver added"
        ])
    }

    /// With no candidate whose trait the caller can see exactly, a dependency's prelude glob, or an import of a trait
    /// of the same name from the same dependency, can still name a trait through a re-export that the tables do not
    /// list. Another dependency's, a glob of a module that is not a prelude, or another trait name cannot.
    func testUnlistedDependencyReexportsResolveWhenNothingExactDoes() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod model {
            pub struct Item;
            impl dep::internal::Thing for Item { fn reveal(&self) {} }
            pub struct W;
            impl dep::widgets::Widget for W { fn render_widget(&self) {} }
        }
        pub mod prelude_user {
            use crate::model::Item;
            use dep::prelude::*;
            fn show(item: Item) { item.reveal(); }
        }
        pub mod other_prelude {
            use crate::model::Item;
            use dep::io::*;
            use other::prelude::*;
            fn hide(item: Item) { item.reveal(); }
        }
        pub mod import_user {
            use crate::model::W;
            use dep::Widget;
            fn draw(w: W) { w.render_widget(); }
        }
        pub mod unrelated {
            use crate::model::W;
            use dep::Gadget;
            use other::Widget;
            fn paint(w: W) { w.render_widget(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { !$0.hasPrefix("model.") }, [
            "import_user.draw -> model.<W as dep::widgets::Widget>.render_widget receiver added",
            "other_prelude.hide -> ?reveal - added",
            "prelude_user.show -> model.<Item as dep::internal::Thing>.reveal receiver added",
            "unrelated.paint -> ?render_widget - added"
        ])
    }

    /// The fallback also serves a local whose type is unknown, when one method of the name is left.
    func testUnlistedDependencyReexportsServeAnUnknownLocal() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod model {
            pub struct W;
            impl dep::widgets::Widget for W { fn render_widget(&self) {} }
        }
        pub mod user {
            use dep::Widget;
            fn hint() { let w = dep::make(); w.render_widget(); }
        }
        pub mod unrelated {
            fn hint() { let w = dep::make(); w.render_widget(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["user.hint", "unrelated.hint"]).filter { !$0.contains("?make") }, [
            "unrelated.hint -> ?render_widget - added",
            "user.hint -> model.<W as dep::widgets::Widget>.render_widget name added"
        ])
    }
}
