@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust `Self::` paths after PR #86: whether a type is `Sized` through what its declarations say, such as a
/// where-clause on the impl's own type, an omitted generic default, a const argument, a gated field, an alias, an
/// associated type, or a declaration in a block.
final class PR86RustSizingTests: XCTestCase {
    func testAWhereClauseOnTheImplsOwnTypeMakesSelfSized() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Full<T: ?Sized>(T);
        impl<T: ?Sized> Full<T> where Self: Sized { fn pick() -> u8 { 4 } }
        impl<T: ?Sized> Full<T> where Full<T>: Sized { fn caller() -> u8 { Self::pick() } }
        impl<T: ?Sized> Full<T> { fn unproven() -> u8 { Self::pick() } }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["Full.caller", "Full.unproven"]), [
            "Full.caller -> Full.pick receiver added",
            "Full.unproven -> ?pick - added"
        ])
    }
}
