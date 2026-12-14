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
    func testQualifiedImplKeepsItsOwnTraitInScopeForDotCalls() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        struct Cart;
        mod traits { pub trait Shop { fn inside(&self); fn helper(&self); } }
        mod other { pub trait Shop { fn helper(self); } }
        impl traits::Shop for Cart {
            fn inside(&self) { self.helper(); }
            fn helper(&self) {}
        }
        impl other::Shop for Cart { fn helper(self) {} }
        """)])
        let target = "<Cart as traits::Shop>.inside -> <Cart as traits::Shop>.helper receiver added"
        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(".inside ->") }, [target])
    }

    func testAnonymousAndRenamedTraitsFollowScopedGlobReexports() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        struct Cart;
        mod defs {
            pub trait Shop { fn checkout(self); }
            pub trait Action { fn save(self); }
        }
        impl Cart { fn checkout(&self) {} fn save(&self) {} }
        impl defs::Shop for Cart { fn checkout(self) {} }
        impl defs::Action for Cart { fn save(self) {} }
        mod anonymous { pub use crate::defs::Shop as _; }
        mod renamed { pub use crate::defs::Action as Renamed; }
        mod hop { pub use crate::anonymous::*; pub use crate::renamed::*; pub use crate::cycle::*; }
        mod cycle { pub use crate::hop::*; }
        mod private { use crate::defs::Shop as _; }

        fn anon(cart: Cart) { use anonymous::*; cart.checkout(); }
        fn renamed(cart: Cart) { use renamed::*; cart.save(); }
        fn through_cycle(cart: Cart) { use cycle::*; cart.save(); }
        fn unnamed_cycle(cart: Cart) { use cycle::*; cart.checkout(); }
        fn private_glob(cart: Cart) { use private::*; cart.checkout(); }
        fn unavailable(cart: Cart) { cart.save(); }
        mod shadow {
            use crate::renamed::*;
            struct Renamed;
            fn local(cart: crate::Cart) { cart.save(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: [
            "anon", "renamed", "through_cycle", "unnamed_cycle", "private_glob", "unavailable", "shadow.local"
        ]), [
            "anon -> <Cart as defs::Shop>.checkout receiver added",
            "private_glob -> Cart.checkout receiver added",
            "renamed -> <Cart as defs::Action>.save receiver added",
            "shadow.local -> Cart.save receiver added",
            "through_cycle -> <Cart as defs::Action>.save receiver added",
            "unavailable -> Cart.save receiver added",
            "unnamed_cycle -> <Cart as defs::Shop>.checkout receiver added"
        ])
    }

    func testAnonymousTraitGlobsRespectEveryVisibilityScope() throws {
        let report = try analyzeMembers([
            ("lib/src/lib.rs", .rust, "", """
            pub struct Cart;
            impl Cart { pub fn buy(&self) {} }
            pub mod defs { pub trait Shop { fn buy(self); } }
            impl defs::Shop for Cart { fn buy(self) {} }
            pub mod restricted {
                pub(self) use crate::defs::Shop as _;
                pub fn local(cart: crate::Cart) { cart.buy(); }
                pub mod child {
                    pub fn allowed(cart: crate::Cart) { use super::*; cart.buy(); }
                    pub fn blocked_hop(cart: crate::Cart) { use crate::hop::*; cart.buy(); }
                }
            }
            pub mod hop { pub use crate::restricted::*; }
            pub mod open { pub use crate::defs::Shop as _; }
            pub mod crate_visible { pub(crate) use crate::defs::Shop as _; }
            pub mod area {
                pub mod nested { pub(in crate::area) use crate::defs::Shop as _; }
                pub mod parent_visible { pub(super) use crate::defs::Shop as _; }
                pub mod private_hop { pub(self) use crate::open::*; }
                pub fn in_area(cart: crate::Cart) { use nested::*; cart.buy(); }
                pub fn in_parent(cart: crate::Cart) { use parent_visible::*; cart.buy(); }
                pub fn blocked_glob(cart: crate::Cart) { use private_hop::*; cart.buy(); }
            }
            fn outside(cart: Cart) { use restricted::*; cart.buy(); }
            fn outside_hop(cart: Cart) { use hop::*; cart.buy(); }
            fn outside_area(cart: Cart) { use area::nested::*; cart.buy(); }
            fn inside_crate(cart: Cart) { use crate_visible::*; cart.buy(); }
            """),
            ("app/src/lib.rs", .rust, "", """
            fn across_crates(cart: lib::Cart) { use lib::crate_visible::*; cart.buy(); }
            fn public_import(cart: lib::Cart) { use lib::open::*; cart.buy(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: [
            "across_crates", "area.blocked_glob", "area.in_area", "area.in_parent", "inside_crate",
            "outside", "outside_area", "outside_hop", "public_import", "restricted.child.allowed",
            "restricted.child.blocked_hop", "restricted.local"
        ]), [
            "across_crates -> Cart.buy receiver added",
            "area.blocked_glob -> Cart.buy receiver added",
            "area.in_area -> <Cart as defs::Shop>.buy receiver added",
            "area.in_parent -> <Cart as defs::Shop>.buy receiver added",
            "inside_crate -> <Cart as defs::Shop>.buy receiver added",
            "outside -> Cart.buy receiver added",
            "outside_area -> Cart.buy receiver added",
            "outside_hop -> Cart.buy receiver added",
            "public_import -> <Cart as defs::Shop>.buy receiver added",
            "restricted.child.allowed -> <Cart as defs::Shop>.buy receiver added",
            "restricted.child.blocked_hop -> Cart.buy receiver added",
            "restricted.local -> <Cart as defs::Shop>.buy receiver added"
        ])
    }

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
