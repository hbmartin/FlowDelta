@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// How Rust calls resolve: modules by file path and inline `mod`, `use` and glob imports, `Self` and type paths,
/// receivers typed by `let`, parameters and constructors, and crates by Cargo's layout.
final class RustReviewResolutionTests: XCTestCase {
    func testCallsResolveThroughModulesUsesAndTypePaths() throws {
        let report = try analyzeMembers([
            ("src/util.rs", .rust, "", "pub fn helper() -> u8 { 1 }\npub fn other() {}\n"),
            ("src/cart.rs", .rust, "", """
            use crate::util::{helper, other as renamed};
            pub struct Cart { total: u8 }
            impl Cart {
                pub fn new() -> Self { Cart { total: helper() } }
                pub fn add(&mut self, n: u8) { self.bump(n); Self::log(); renamed(); }
                fn bump(&mut self, n: u8) { self.total += n; }
                fn log() {}
            }
            pub fn run(seed: &mut Cart) {
                let mut cart = Cart::new();
                cart.add(1);
                seed.bump(2);
                crate::util::other();
            }
            pub fn by_path(cart: Cart) { Cart::add(&mut cart, 3); }
            """)
        ])

        // A type path calls the type's callable as a member call does, so it resolves by receiver.
        XCTAssertEqual(callEdges(in: report, from: ["Cart.new", "Cart.add", "run", "by_path"]), [
            "Cart.add -> Cart.bump receiver added",
            "Cart.add -> Cart.log receiver added",
            "Cart.add -> other direct added",
            "Cart.new -> helper direct added",
            "by_path -> Cart.add receiver added",
            "run -> Cart.add receiver added",
            "run -> Cart.bump receiver added",
            "run -> Cart.new receiver added",
            "run -> other direct added"
        ])
    }

    func testInlineModulesSeeTheirParentOnlyThroughSuperAndGlobs() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub fn helper() {}
        mod tests {
            use super::*;
            fn uses_glob() { helper(); }
        }
        mod plain {
            fn sees_nothing() { helper(); }
            fn through_super() { super::helper(); }
            fn through_crate() { crate::helper(); }
        }
        """)])

        let callers: Set = ["tests.uses_glob", "plain.sees_nothing", "plain.through_super", "plain.through_crate"]
        XCTAssertEqual(callEdges(in: report, from: callers), [
            "plain.sees_nothing -> ?helper - added",
            "plain.through_crate -> helper direct added",
            "plain.through_super -> helper direct added",
            "tests.uses_glob -> helper direct added"
        ])
    }

    func testTraitImplMethodsResolveThroughTheirType() throws {
        let report = try analyzeMembers([("src/shape.rs", .rust, "", """
        pub trait Shape { fn area(&self) -> f64; }
        pub struct Circle { r: f64 }
        pub struct Square { s: f64 }
        impl Shape for Circle { fn area(&self) -> f64 { self.r } }
        impl Shape for Square { fn area(&self) -> f64 { self.s } }
        pub fn measure(c: &Circle, boxed: Box<Square>, shapes: Vec<Circle>) -> f64 {
            let mut total = c.area() + boxed.area();
            for shape in shapes.iter() { total += shape.area(); }
            total
        }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["measure"]), [
            "measure -> <Circle as Shape>.area receiver added",
            "measure -> <Square as Shape>.area receiver added",
            "measure -> ?iter - added"
        ])
    }

    func testCratesSeeEachOtherOnlyThroughTheirNames() throws {
        let report = try analyzeMembers([
            ("crates/my-core/src/lib.rs", .rust, "", "pub fn shared() {}\n"),
            ("crates/app/src/main.rs", .rust, "", """
            use my_core::shared as imported;
            fn main() { imported(); }
            fn qualified() { my_core::shared(); }
            fn unrelated() { shared(); }
            """)
        ])

        XCTAssertEqual(callEdges(in: report, from: ["main", "qualified", "unrelated"]), [
            "main -> shared direct added",
            "qualified -> shared direct added",
            "unrelated -> ?shared - added"
        ])
    }

    func testMacroArgumentsCallAndArityKeepsMethodsApartFromPaths() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Counter;
        impl Counter {
            pub fn step(&self, by: u8) -> u8 { by }
        }
        pub fn total() -> u8 { 0 }
        pub fn report(c: Counter) {
            println!("{} {}", total(), c.step(1));
            Counter::step(&c, 1, 2);
        }
        """)])

        XCTAssertEqual(callEdges(in: report, from: ["report"]), [
            "report -> ?step - added",
            "report -> Counter.step receiver added",
            "report -> total direct added"
        ])
    }
}
