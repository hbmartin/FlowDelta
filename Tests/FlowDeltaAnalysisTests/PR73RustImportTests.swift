@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Calls that depend on which crate a Cargo target is, on a module's inner `cfg`, and on what a `use` named like its
/// own crate binds.
final class PR73RustImportTests: XCTestCase {
    func testAnImportNamedLikeItsCrateCanNameAType() throws {
        let report = try analyzeMembers([
            ("crates/widget/src/lib.rs", .rust, "", """
            pub struct widget;
            impl widget {
                pub fn make() -> Self { Self }
                pub fn finish(&self) {}
            }
            pub fn make() -> u8 { 1 }
            """),
            ("app/src/main.rs", .rust, "", "use widget::widget;\nfn main() { widget::make().finish(); }")
        ])
        XCTAssertEqual(callEdges(in: report, from: ["main"]), [
            "main -> widget.finish receiver added", "main -> widget.make receiver added"
        ])
    }

    func testChainedImportsKeepTheirDeclarationScopeAcrossReexportsAndGlobs() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod models { pub struct Cart; impl Cart { pub fn save(&self) {} } }
        mod decoy { pub struct Cart; impl Cart { pub fn save(&self) {} } }
        mod api {
            use crate::models as m;
            pub use m::Cart;
        }
        use crate::models as m;
        use m::Cart;
        fn direct(c: Cart) {
            use crate::decoy as m;
            c.save();
            let _ = std::marker::PhantomData::<m::Cart>;
        }
        fn exported(c: api::Cart) { c.save(); }
        mod client {
            use crate::models as m;
            use m::*;
            pub fn glob(c: Cart) { c.save(); }
        }
        """)])
        XCTAssertEqual(
            callEdges(in: report, from: ["direct", "exported", "client.glob"])
                .filter { $0.contains(".save ") },
            [
                "client.glob -> models.Cart.save receiver added",
                "direct -> models.Cart.save receiver added",
                "exported -> models.Cart.save receiver added"
            ]
        )
    }

    func testValueAliasLeavesTheLocalModuleAvailableInTheTypeNamespace() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod helper { pub fn marker() {} }
        mod api { pub struct Cart; impl Cart { pub fn save(&self) {} } }
        mod decoy { pub struct Cart; impl Cart { pub fn save(&self) {} } }
        use helper::marker as api;
        fn both(c: api::Cart) { api(); c.save(); }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["both"]), [
            "both -> api.Cart.save receiver added", "both -> helper.marker direct added"
        ])
    }

    func testImportCyclesLeaveTheReceiverUnresolved() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod decoy { pub struct Cart; impl Cart { pub fn save(&self) {} } }
        use second as first;
        use first as second;
        fn read(c: first::Cart) { c.save(); }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["read"]), ["read -> ?save - added"])
    }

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

    /// `use trace::trace;` imports the crate's function, so `trace::` still names the crate: its types, its other
    /// functions and the imported function itself all resolve, and so does a receiver typed through the crate.
    func testImportNamedLikeItsCrateLeavesPathsThroughTheCrateAlone() throws {
        let report = try analyzeMembers([
            ("crates/trace/src/lib.rs", .rust, "", """
            pub struct Span;
            impl Span {
                pub fn new() -> Span { Span }
                pub fn finish(&self) {}
            }
            pub fn emit() {}
            pub fn trace() {}
            """),
            ("app/src/main.rs", .rust, "", """
            use trace::trace;
            fn main() { trace::Span::new(); trace::emit(); trace(); }
            fn typed(span: trace::Span) { span.finish(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["main", "typed"]), [
            "main -> Span.new receiver added", "main -> emit direct added", "main -> trace direct added",
            "typed -> Span.finish receiver added"
        ])
    }

    /// When the crate does declare a module of its own name, the import names that module and paths go through it.
    func testImportOfAModuleNamedLikeItsCrateStillExpands() throws {
        let report = try analyzeMembers([
            ("crates/trace/src/lib.rs", .rust, "", """
            pub mod trace {
                pub struct Span;
                impl Span {
                    pub fn new() -> Span { Span }
                    pub fn finish(&self) {}
                }
                pub fn emit() {}
            }
            pub fn emit() {}
            """),
            ("app/src/main.rs", .rust, "", """
            use trace::trace;
            fn main() { trace::Span::new(); trace::emit(); }
            fn typed(span: trace::Span) { span.finish(); }
            fn bound() {
                let span: trace::Span = trace::Span::new();
                span.finish();
            }
            fn chained() { trace::Span::new().finish(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["main"]), [
            "main -> trace.Span.new receiver added", "main -> trace.emit direct added"
        ])
        // A type annotation and a factory's result read the import as the qualifier of a call does.
        XCTAssertEqual(callEdges(in: report, from: ["typed", "bound", "chained"]), [
            "bound -> trace.Span.finish receiver added", "bound -> trace.Span.new receiver added",
            "chained -> trace.Span.finish receiver added", "chained -> trace.Span.new receiver added",
            "typed -> trace.Span.finish receiver added"
        ])
    }
}
