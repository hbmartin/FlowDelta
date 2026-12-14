@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust projections, imports, trait visibility and call results after PR #78.
final class PR78RustResolutionTests: XCTestCase {
    /// A projection that names itself twice branches at every level, so each repeat must end the search rather than
    /// the depth limit, which would leave about 2^31 calls.
    func testRepeatedProjectionsEndTheSearch() throws {
        let edges = try finishing(within: 60) { [self] in
            try callEdges(in: analyzeMembers([("src/lib.rs", .rust, "", """
            pub struct A;
            pub struct B;
            pub struct C;
            pub struct Pair<X, Y>(X, Y);
            impl A { pub fn load() {} }
            impl B { pub fn load() {} }
            impl C { pub fn load() {} }
            pub trait Twice { type Item; }
            impl Twice for A { type Item = <Pair<<A as Twice>::Item, <A as Twice>::Item> as Twice>::Item; }
            impl<T> Twice for Pair<T, T> { type Item = T; }
            pub trait Loop { type Next; }
            impl Loop for B { type Next = <C as Loop>::Next; }
            impl Loop for C { type Next = <B as Loop>::Next; }
            fn branching() { <A as Twice>::Item::load(); }
            fn cycle() { <B as Loop>::Next::load(); }
            """)]), from: ["branching", "cycle"])
        }
        XCTAssertEqual(edges, ["branching -> ?load - added", "cycle -> ?load - added"])
    }
}

extension PR78RustResolutionTests {
    /// What `work` returns, or a failure when it does not finish within `seconds`. The work runs on its own thread
    /// with a main-thread-sized stack and keeps running if it hangs, so a hang fails this test instead of the run.
    func finishing<Value>(within seconds: Int, _ work: @escaping () throws -> Value) throws -> Value {
        let handoff = BoundedHandoff(work)
        let thread = Thread { handoff.run() }
        thread.stackSize = 8 << 20
        thread.start()
        return try XCTUnwrap(handoff.wait(seconds: seconds), "did not finish within \(seconds) seconds").get()
    }
}

/// Hands work to the worker thread and its outcome back; the semaphore orders every access to the outcome.
private final class BoundedHandoff<Value>: @unchecked Sendable {
    private let work: () throws -> Value
    private var result: Result<Value, any Error>?
    private let finished = DispatchSemaphore(value: 0)

    init(_ work: @escaping () throws -> Value) {
        self.work = work
    }

    func run() {
        result = Result { try work() }
        finished.signal()
    }

    func wait(seconds: Int) -> Result<Value, any Error>? {
        finished.wait(timeout: .now() + .seconds(seconds)) == .success ? result : nil
    }
}
