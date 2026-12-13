@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust result and type origins after PR #73: the results that several declarations of one owner agree on, files that
/// two crates include, types behind a glob or a re-export, renamed and re-exported owners, qualified-self paths,
/// reference `impl`s and files without syntax facts.
final class PR73RustMemberTests: XCTestCase {
    // MARK: Agreeing results

    /// Each `impl From<_> for Cart` declares `from`, and they all name the one type, so the call's result is `Cart`.
    func testSameOwnerFactoriesThatAgreeGiveTheirResult() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct A;
        pub struct B;
        pub struct Cart;
        pub struct Crate;
        impl Cart { pub fn pack_order(&self) {} }
        impl Crate { pub fn seal_lid(&self) {} }
        impl From<A> for Cart { fn from(_: A) -> Self { Cart } }
        impl From<B> for Cart { fn from(_: B) -> Self { Cart } }
        impl From<A> for Crate { fn from(_: A) -> Crate { Crate } }
        impl From<B> for Crate { fn from(_: B) -> Crate { Crate } }
        pub fn chained(a: A) { Cart::from(a).pack_order(); }
        pub fn bound(b: B) { let cart = Cart::from(b); cart.pack_order(); }
        pub fn spelled(a: A) { Crate::from(a).seal_lid(); }
        """)])

        XCTAssertEqual(calls(in: report, from: ["chained", "bound", "spelled"], to: ["pack_order", "seal_lid"]), [
            "bound -> Cart.pack_order receiver src/lib.rs",
            "chained -> Cart.pack_order receiver src/lib.rs",
            "spelled -> Crate.seal_lid receiver src/lib.rs"
        ])
    }

    /// A file that a library and a binary both include declares each callable once per crate, which is one result.
    func testAFactoryInAFileOfTwoCratesGivesItsResult() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "pub mod config;\n"),
            ("src/main.rs", .rust, "", "mod config;\nfn main() {}\n"),
            ("src/config.rs", .rust, "", """
            pub struct Config;
            impl Config {
                pub fn load() -> Config { Config }
                pub fn open() -> Self { Config }
                pub fn apply_settings(&self) {}
            }
            pub fn spelled() { Config::load().apply_settings(); }
            pub fn owned() { let config = Config::open(); config.apply_settings(); }
            """)
        ])

        XCTAssertEqual(calls(in: report, from: ["spelled", "owned"], to: ["apply_settings"]), [
            "owned -> Config.apply_settings receiver src/config.rs",
            "spelled -> Config.apply_settings receiver src/config.rs"
        ])
    }

    /// Two declarations of one owner that name different types say nothing about the call's result, and neither do
    /// two that spell one name where different block-scoped imports give it different meanings.
    func testSameOwnerFactoriesThatDisagreeStayAmbiguous() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct A;
        pub struct B;
        pub struct Shop;
        pub struct Cart;
        pub struct Parcel;
        impl Cart { pub fn pack_order(&self) {} }
        impl Parcel { pub fn pack_order(&self) {} }
        pub trait FromA { fn make(a: A) -> Cart; }
        pub trait FromB { fn make(b: B) -> Parcel; }
        impl FromA for Shop { fn make(_: A) -> Cart { Cart } }
        impl FromB for Shop { fn make(_: B) -> Parcel { Parcel } }
        pub fn chained(a: A) { Shop::make(a).pack_order(); }
        pub fn bound(b: B) { let made = Shop::make(b); made.pack_order(); }
        pub struct Depot;
        pub fn carts() {
            use crate::Cart as Out;
            impl Depot { pub fn stock(_: A) -> Out { Cart } }
        }
        pub fn parcels() {
            use crate::Parcel as Out;
            impl Depot { pub fn stock(_: B) -> Out { Parcel } }
        }
        pub fn scoped(a: A) { Depot::stock(a).pack_order(); }
        """)])

        XCTAssertEqual(calls(in: report, from: ["chained", "bound", "scoped"], to: ["pack_order"]), [
            "bound -> ?pack_order -",
            "chained -> ?pack_order -",
            "scoped -> ?pack_order -"
        ])
    }

    // MARK: Support

    /// Each call from the callers whose short names are listed to a callee whose short name is, as
    /// `caller -> callee resolution path`, where an external callee reads as `?name` with no path.
    private func calls(
        in report: RevisionFlowDeltaReport, from callers: Set<String>, to callees: Set<String>
    ) -> [String] {
        guard let graph = report.callGraph else { return [] }
        let nodes = Dictionary(graph.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return graph.edges.compactMap { edge -> String? in
            guard let caller = nodes[edge.caller], let callee = nodes[edge.callee] else { return nil }
            let from = String(caller.name.prefix { $0 != "(" })
            let name = String(callee.name.prefix { $0 != "(" })
            guard callers.contains(from), let short = name.split(separator: ".").last, callees.contains(String(short))
            else { return nil }
            let target = callee.external ? "?\(name) -" : "\(name) \(edge.resolution?.rawValue ?? "-")"
            return "\(from) -> \(target)\(callee.path.map { " " + $0 } ?? "")"
        }.sorted()
    }
}
