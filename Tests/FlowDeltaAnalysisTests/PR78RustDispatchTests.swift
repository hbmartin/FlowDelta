@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust method dispatch after PR #78: the form a `Self` value takes, inherent items first for `Self::` paths, and
/// receivers whose form is unknown or whose method takes `self` through another type.
final class PR78RustDispatchTests: XCTestCase {
    /// A value that `Self::default()` builds is the impl's own type, whatever form `self` takes in the caller; `self`
    /// itself, bare or in parentheses, keeps the caller's form.
    func testASelfValueTakesTheImplOwnersFormAndSelfTakesTheCallers() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        #[derive(Default)]
        pub struct Set;
        pub trait Tr { fn consume(self); }
        pub trait Tr2 { fn consume(self); }
        impl Tr for Set { fn consume(self) {} }
        impl Tr2 for &Set { fn consume(self) {} }
        impl Set {
            pub fn fresh(&self) { Self::default().consume() }
            pub fn mine(&self) { self.consume() }
            pub fn wrapped(&self) { (self).consume() }
        }
        """)])

        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.hasPrefix("Set.") && $0.contains("consume") }, [
            "Set.fresh -> <Set as Tr>.consume receiver added",
            "Set.mine -> <&Set as Tr2>.consume receiver added",
            "Set.wrapped -> <&Set as Tr2>.consume receiver added"
        ])
    }
}
