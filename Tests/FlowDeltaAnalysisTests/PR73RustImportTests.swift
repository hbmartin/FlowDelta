@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Calls that depend on which crate a Cargo target is, on a module's inner `cfg`, and on what a `use` named like its
/// own crate binds.
final class PR73RustImportTests: XCTestCase {
    /// A test of a package nested under `examples/` is a crate root, so the module it declares beside itself is its
    /// child and a path through that module resolves.
    func testTestOfANestedExamplePackageCallsItsOwnModule() throws {
        let report = try analyzeMembers([
            ("examples/demo/tests/api.rs", .rust, "", "mod common;\nfn run() { common::setup(); }\n"),
            ("examples/demo/tests/common/mod.rs", .rust, "", "pub fn setup() {}\n")
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run"]), ["run -> setup direct added"])
    }

    /// A module file that opens with `#![cfg(test)]` is test code even when `mod tests;` has no attribute, so code
    /// outside tests does not call into it.
    func testProductionCodeDoesNotCallIntoAnInnerCfgTestModule() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "mod tests;\npub fn run() { tests::helper(); }\n"),
            ("src/tests/mod.rs", .rust, "", "#![cfg(test)]\npub fn helper() {}\npub fn check() { helper(); }\n")
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run", "check"]), [
            "check -> helper direct added", "run -> ?helper - added"
        ])
    }
}
