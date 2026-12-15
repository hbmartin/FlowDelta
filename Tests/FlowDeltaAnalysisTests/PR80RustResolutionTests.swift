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
}
