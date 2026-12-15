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
}
