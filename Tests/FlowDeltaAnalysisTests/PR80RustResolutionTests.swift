@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust pinned receivers and trait visibility after PR #80.
final class PR80RustResolutionTests: XCTestCase {
    /// A `Pin` dereferences to its pointer's target, so with no pinned method the lookup starts at the value and an
    /// inherent `&self` method wins over a trait's `&mut self` one. A method that takes `self` pinned still comes
    /// first.
    func testAPinnedReceiverWithoutAPinnedMethodStartsAtItsTarget() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        use std::pin::Pin;
        pub struct T;
        pub trait Tr { fn m(&mut self); }
        impl T { pub fn m(&self) {} }
        impl Tr for T { fn m(&mut self) {} }
        pub fn f(p: Pin<&mut T>) { p.m() }
        pub struct S;
        pub trait Step { fn m(&mut self); }
        impl S {
            pub fn m(&self) {}
            pub fn run(self: Pin<&mut Self>) { self.m(); }
        }
        impl Step for S { fn m(&mut self) {} }
        pub struct P;
        impl P { pub fn m(&self) {} }
        pub trait Poll { fn m(self: Pin<&mut Self>); }
        impl Poll for P { fn m(self: Pin<&mut Self>) {} }
        pub fn g(p: Pin<&mut P>) { p.m() }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["f", "S.run", "g"]), [
            "S.run -> S.m receiver added",
            "f -> T.m receiver added",
            "g -> <P as Poll>.m receiver added"
        ])
    }

    /// An impl compiles only where its trait's name resolves, so the impl's own module can call a trait it names in
    /// one segment even when only a glob of an unanalyzed crate brings the name in. Another module cannot.
    func testATraitOnlyAGlobNamesIsCallableInTheImplsModule() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod widgets {
            use dep::prelude::*;
            pub struct W;
            impl Widget for W { fn draw(&self) {} }
            pub fn f(w: &W) { w.draw(); }
        }
        pub mod sink {
            use std::io::*;
            pub struct S;
            impl Write for S {
                fn write(&mut self, b: &[u8]) -> Result<usize> { Ok(0) }
                fn flush(&mut self) -> Result<()> { Ok(()) }
            }
            pub fn run(s: &mut S) { let _ = s.flush(); }
        }
        pub mod outside {
            use crate::sink::S;
            use crate::widgets::W;
            pub fn f(w: &W) { w.draw(); }
            pub fn run(s: &mut S) { let _ = s.flush(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["widgets.f", "sink.run", "outside.f", "outside.run"]), [
            "outside.f -> ?draw - added",
            "outside.run -> ?flush - added",
            "sink.run -> sink.<S as Write>.flush receiver added",
            "widgets.f -> widgets.<W as Widget>.draw receiver added"
        ])
    }

    /// A dependency's root can re-export a trait that an impl names at a deeper path, so importing the crate's trait
    /// of that name, under any name or through a glob, calls the impl. Another crate's trait of the name is another
    /// trait, and standard library paths name a trait exactly.
    func testADependencysTraitMatchesItsReexport() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod model {
            pub struct Order;
            impl serde::ser::Serialize for Order { fn serialize(&self) {} }
            pub struct Disk;
            impl std::os::windows::fs::FileExt for Disk { fn seek_read(&self) {} }
        }
        pub mod api {
            use crate::model::{Disk, Order};
            use serde::Serialize as Ser;
            use std::os::unix::fs::FileExt;
            fn save(order: Order) { order.serialize(); }
            fn read(disk: Disk) { disk.seek_read(); }
        }
        pub mod anonymous {
            use crate::model::Order;
            use serde::Serialize as _;
            fn save(order: Order) { order.serialize(); }
        }
        pub mod other {
            use crate::model::Order;
            use erased_serde::Serialize;
            fn save(order: Order) { order.serialize(); }
        }
        pub mod reexports {
            pub use serde::Serialize;
        }
        pub mod forwarded {
            use crate::model::Order;
            use crate::reexports::*;
            fn save(order: Order) { order.serialize(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { !$0.hasPrefix("model.") }, [
            "anonymous.save -> model.<Order as serde::ser::Serialize>.serialize receiver added",
            "api.read -> ?seek_read - added",
            "api.save -> model.<Order as serde::ser::Serialize>.serialize receiver added",
            "forwarded.save -> model.<Order as serde::ser::Serialize>.serialize receiver added",
            "other.save -> ?serialize - added"
        ])
    }

    func testADependencysPreludeGlobBringsInItsDocumentedTraits() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub mod conn {
            pub struct Conn;
            impl futures::Sink<u8> for Conn { fn start_send(&self) {} }
            impl futures::io::AsyncRead for Conn { fn poll_read(&self) {} }
            impl futures::stream::Stream for Conn { fn poll_next(&self) {} }
            pub struct Out;
            impl tokio::io::AsyncWriteExt for Out { fn write_all(&self) {} }
        }
        pub mod user {
            use crate::conn::{Conn, Out};
            use futures::prelude::*;
            fn go(c: Conn) { c.start_send(); c.poll_read(); c.poll_next(); }
            fn write(o: Out) { o.write_all(); }
        }
        pub mod tokio_user {
            use crate::conn::{Conn, Out};
            use tokio::prelude::*;
            fn go(c: Conn) { c.start_send(); }
            fn write(o: Out) { o.write_all(); }
        }
        pub mod narrow {
            use crate::conn::Conn;
            use futures::io::*;
            fn go(c: Conn) { c.start_send(); c.poll_read(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report.callGraph).filter { !$0.hasPrefix("conn.") }, [
            "narrow.go -> ?start_send - added",
            "narrow.go -> conn.<Conn as futures::io::AsyncRead>.poll_read receiver added",
            "tokio_user.go -> ?start_send - added",
            "tokio_user.write -> conn.<Out as tokio::io::AsyncWriteExt>.write_all receiver added",
            "user.go -> conn.<Conn as futures::Sink<u8>>.start_send receiver added",
            "user.go -> conn.<Conn as futures::io::AsyncRead>.poll_read receiver added",
            "user.go -> conn.<Conn as futures::stream::Stream>.poll_next receiver added",
            "user.write -> ?write_all - added"
        ])
    }

    func testDependencyImportsKeepUnrelatedTraitsDistinct() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod model {
            pub struct Widget;
            impl dep::left::Ops for Widget { fn act(&self) {} }
            impl dep::right::Ops for Widget { fn act(&mut self) {} }
            pub struct Connection;
            impl dep::feature::prelude::Network for Connection { fn poll(&mut self) {} }
            impl dep::internal::PrivateNetwork for Connection { fn poll(&self) {} }
        }
        mod caller {
            use crate::model::{Connection, Widget};
            use dep::right::Ops;
            use dep::feature::prelude::*;
            fn name(mut w: Widget) { w.act(); }
            fn prelude(mut c: Connection) { c.poll(); }
        }
        mod boundary {
            struct Sink;
            trait Local { fn flush(&mut self); }
            impl Local for Sink { fn flush(&mut self) {} }
            impl std::io::Write for Sink {
                fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> { Ok(bytes.len()) }
                fn flush(&mut self) -> std::io::Result<()> { Ok(()) }
            }
            use io::mock::Write;
            fn scope(mut sink: Sink) { sink.flush(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["caller.name", "caller.prelude", "boundary.scope"]), [
            "boundary.scope -> boundary.<Sink as Local>.flush receiver added",
            "caller.name -> model.<Widget as dep::right::Ops>.act receiver added",
            "caller.prelude -> model.<Connection as dep::feature::prelude::Network>.poll receiver added"
        ])
    }

    func testBlockScopedFormattingGlobCannotCompeteWithIOWriteOutsideTheBlock() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        struct Sink;
        const _: () = {
            use std::fmt::*;
            impl Write for Sink {
                fn write_str(&mut self, _: &str) -> Result { Ok(()) }
                fn write_fmt(&mut self, _: Arguments<'_>) -> Result { Ok(()) }
            }
            fn inner(sink: &mut Sink, args: Arguments<'_>) { let _ = sink.write_fmt(args); }
        };
        impl std::io::Write for Sink {
            fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> { Ok(bytes.len()) }
            fn flush(&mut self) -> std::io::Result<()> { Ok(()) }
            fn write_fmt(&mut self, _: std::fmt::Arguments<'_>) -> std::io::Result<()> { Ok(()) }
        }
        fn outer(sink: &mut Sink, args: std::fmt::Arguments<'_>) {
            use std::io::Write;
            let _ = sink.write_fmt(args);
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["inner", "outer"]), [
            "inner -> <Sink as Write>.write_fmt receiver added",
            "outer -> <Sink as std::io::Write>.write_fmt receiver added"
        ])
    }
}
