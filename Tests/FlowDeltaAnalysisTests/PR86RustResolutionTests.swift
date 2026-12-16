@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust method scope after PR #86: the builtin prelude under unknown globs, files that several crates compile,
/// re-exports between dependency paths, imports that inner blocks shadow, and the tokio prelude.
final class PR86RustResolutionTests: XCTestCase {
    /// An unknown dependency prelude does not take std's `Clone` out of method scope. If it exported `Dup`, the call
    /// would be ambiguous and would not compile, so the only edge is to `Clone`'s method.
    func testAnUnknownPreludeKeepsTheStandardCloneEdge() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "mod a;\nmod b;\n"),
            ("src/a.rs", .rust, "", """
            use dep::prelude::*;
            use crate::b::Token;
            fn copy(t: Token) -> Token { t.clone() }
            """),
            ("src/b.rs", .rust, "", """
            pub struct Token;
            impl Clone for Token { fn clone(&self) -> Self { Token } }
            impl dep::ops::Dup for Token { fn clone(&self) -> Self { Token } }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["copy"]), [
            "copy -> <Token as Clone>.clone receiver added"
        ])
    }

    func testAnUnknownPreludeLeavesTheStandardCloneInScope() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "mod a;\nmod b;\n"),
            ("src/a.rs", .rust, "", """
            use dep::prelude::*;
            use crate::b::Token;
            fn copy(t: Token) -> Token { t.clone() }
            """),
            ("src/b.rs", .rust, "", """
            pub struct Token;
            impl Clone for Token { fn clone(&self) -> Self { Token } }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["copy"]), [
            "copy -> <Token as Clone>.clone receiver added"
        ])
    }

    /// A file that a library and a binary both compile calls each crate's own trait through the same impl.
    func testASharedModuleCallsTheTraitOfEachCrateThatCompilesIt() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "pub trait Store { fn fetch(&self) -> u8; }\nmod shared;\n"),
            ("src/main.rs", .rust, "", "pub trait Store { fn fetch(&self) -> u8; }\nmod shared;\nfn main() {}\n"),
            ("src/shared.rs", .rust, "", """
            use crate::Store;
            pub struct Mem;
            impl Store for Mem { fn fetch(&self) -> u8 { 1 } }
            fn call(m: Mem) -> u8 { m.fetch() }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["call"]), [
            "call -> <Mem as Store>.fetch receiver added"
        ])
    }

    /// A dependency can re-export a trait at its root or from a prelude, whichever of the two paths the impl and the
    /// import each write.
    func testARootOrPreludePathCanNameATraitFromAnyModuleOfTheDependency() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod model {
            pub struct W;
            impl dep::Widget for W { fn render_widget(&self) {} }
            pub struct X;
            impl dep::internal::Ops for X { fn operate(&self) {} }
        }
        pub mod widget_user {
            use crate::model::W;
            use dep::widgets::Widget;
            fn draw(w: W) { w.render_widget(); }
        }
        pub mod ops_user {
            use crate::model::X;
            use dep::prelude::Ops;
            fn run(x: X) { x.operate(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["widget_user.draw", "ops_user.run"]), [
            "ops_user.run -> model.<X as dep::internal::Ops>.operate receiver added",
            "widget_user.draw -> model.<W as dep::Widget>.render_widget receiver added"
        ])
    }

    /// A block that imports a function or another trait under the name of an imported trait hides the name, but
    /// the outer trait stays in method scope. A block's own import stays inside the block.
    func testAnInnerImportOfTheSameNameKeepsAnAnalyzedTraitInScope() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod traits {
            pub trait Ops { fn operate(&self); }
            pub trait Thing { fn other(&self); }
        }
        pub mod helpers {
            #[allow(non_snake_case)]
            pub fn Ops() {}
        }
        pub mod model {
            pub struct X;
            impl crate::traits::Ops for X { fn operate(&self) {} }
        }
        pub mod function_user {
            use crate::model::X;
            use crate::traits::Ops;
            fn run(x: X) {
                use crate::helpers::Ops;
                x.operate();
            }
        }
        pub mod trait_user {
            use crate::model::X;
            use crate::traits::Ops;
            fn run(x: X) {
                use crate::traits::Thing as Ops;
                x.operate();
            }
        }
        pub mod block_user {
            use crate::model::X;
            fn inside(x: X) {
                use crate::traits::Ops;
                x.operate();
            }
            fn outside(x: X) { x.operate(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "function_user.run", "trait_user.run", "block_user.inside", "block_user.outside"
        ]), [
            "block_user.inside -> model.<X as crate::traits::Ops>.operate receiver added",
            "block_user.outside -> ?operate - added",
            "function_user.run -> model.<X as crate::traits::Ops>.operate receiver added",
            "trait_user.run -> model.<X as crate::traits::Ops>.operate receiver added"
        ])
    }

    func testAnInnerImportOfTheSameNameKeepsADependencyReexportInScope() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod traits {
            pub trait Thing { fn other(&self); }
        }
        pub mod helpers {
            #[allow(non_snake_case)]
            pub fn Widget() {}
        }
        pub mod model {
            pub struct W;
            impl dep::widgets::Widget for W { fn render_widget(&self) {} }
        }
        pub mod function_user {
            use crate::model::W;
            use dep::Widget;
            fn draw(w: W) {
                use crate::helpers::Widget;
                w.render_widget();
            }
        }
        pub mod trait_user {
            use crate::model::W;
            use dep::Widget;
            fn draw(w: W) {
                use crate::traits::Thing as Widget;
                w.render_widget();
            }
        }
        pub mod block_user {
            use crate::model::W;
            fn inside(w: W) {
                use dep::Widget;
                w.render_widget();
            }
            fn outside(w: W) { w.render_widget(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "function_user.draw", "trait_user.draw", "block_user.inside", "block_user.outside"
        ]), [
            "block_user.inside -> model.<W as dep::widgets::Widget>.render_widget receiver added",
            "block_user.outside -> ?render_widget - added",
            "function_user.draw -> model.<W as dep::widgets::Widget>.render_widget receiver added",
            "trait_user.draw -> model.<W as dep::widgets::Widget>.render_widget receiver added"
        ])
    }

    /// Tokio 0.2's prelude names `AsyncRead` and imports `AsyncReadExt` as `_`, so both are in scope exactly and win
    /// over a speculative re-export. Other versions' preludes differ, so an unlisted tokio trait can still be one.
    func testTheTokioPreludeListsItsTraitsWithoutExcludingOthers() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod conn {
            pub struct Conn;
            impl tokio::io::AsyncRead for Conn { fn poll_read(&self) {} }
            impl tokio::io::AsyncReadExt for Conn { fn read_u8(&self) {} }
            impl tokio::stream::StreamExt for Conn { fn next_item(&self) {} }
            impl tokio::net::Probe for Conn {
                fn poll_read(&self) {}
                fn read_u8(&self) {}
            }
        }
        pub mod user {
            use crate::conn::Conn;
            use tokio::prelude::*;
            fn listed(c: Conn) { c.poll_read(); }
            fn anonymous(c: Conn) { c.read_u8(); }
            fn unlisted(c: Conn) { c.next_item(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["user.listed", "user.anonymous", "user.unlisted"]), [
            "user.anonymous -> conn.<Conn as tokio::io::AsyncReadExt>.read_u8 receiver added",
            "user.listed -> conn.<Conn as tokio::io::AsyncRead>.poll_read receiver added",
            "user.unlisted -> conn.<Conn as tokio::stream::StreamExt>.next_item receiver added"
        ])
    }

    /// An inner binding of the same name does not take an unindexed trait's import out of method scope either.
    func testAnInnerImportOfTheSameNameKeepsAnUnindexedTraitInScope() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod store;
        pub mod other { pub trait Thing { fn other(&self); } }
        pub mod helpers {
            #[allow(non_snake_case)]
            pub fn Store() {}
        }
        use crate::store::Store;
        pub struct Mem;
        impl Store for Mem { fn sibling(&self) -> u8 { 21 } }
        fn plain(m: Mem) -> u8 { m.sibling() }
        fn function_shadow(m: Mem) -> u8 {
            use crate::helpers::Store;
            m.sibling()
        }
        fn trait_shadow(m: Mem) -> u8 {
            use crate::other::Thing as Store;
            m.sibling()
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["plain", "function_shadow", "trait_shadow"]), [
            "function_shadow -> <Mem as Store>.sibling receiver added",
            "plain -> <Mem as Store>.sibling receiver added",
            "trait_shadow -> <Mem as Store>.sibling receiver added"
        ])
    }

    /// A trait that tokio's prelude names is `tokio::io`'s, so an impl under the glob matches a caller's import of it.
    func testTheTokioPreludesNamedTraitsKeepTheirIOIdentity() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod conn {
            use tokio::prelude::*;
            pub struct Conn;
            impl AsyncRead for Conn { fn poll_read(&self) {} }
            impl AsyncWrite for Conn { fn poll_write(&self) {} }
        }
        pub mod user {
            use crate::conn::Conn;
            use tokio::io::{AsyncRead, AsyncWrite};
            fn go(c: Conn) { c.poll_read(); c.poll_write(); }
        }
        pub mod stranger {
            use crate::conn::Conn;
            fn go(c: Conn) { c.poll_read(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["user.go", "stranger.go"]), [
            "stranger.go -> ?poll_read - added",
            "user.go -> conn.<Conn as AsyncRead>.poll_read receiver added",
            "user.go -> conn.<Conn as AsyncWrite>.poll_write receiver added"
        ])
    }
}
