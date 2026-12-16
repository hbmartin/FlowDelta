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
}
