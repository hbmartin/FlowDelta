@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust `Self::` paths after PR #80: the bounds a candidate requires of the caller.
final class PR80RustDispatchTests: XCTestCase {
    /// A bound on the called function's own type parameter is met at the call site, so it never keeps a `Self::`
    /// path from its function, in the same impl or another.
    func testACalleesOwnGenericBoundsDoNotBlockASelfPath() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub struct Config;
        impl Config {
            pub fn new<P: AsRef<str>>(p: P) -> Self { Config }
            pub fn named<P>(p: P) -> Self where P: Into<String> { Config }
            pub fn fresh() -> Self { Self::new("x") }
            pub fn labeled() -> Self { Self::named("x") }
        }
        impl Default for Config { fn default() -> Self { Self::new("y") } }
        """)])

        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(" -> Config.") || $0.contains(" -> ?") }, [
            "<Config as Default>.default -> Config.new receiver added",
            "Config.fresh -> Config.new receiver added",
            "Config.labeled -> Config.named receiver added"
        ])
    }

    /// A function's bound on its impl's parameter is still a requirement on the caller.
    func testAMethodBoundOnTheImplsParameterStillBindsTheCaller() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Marker {}
        pub trait Run { fn run(); }
        pub struct Item<T>(T);
        impl<T> Item<T> {
            fn m_helper() where T: Marker {}
            fn plain() { Self::m_helper(); }
        }
        impl<T> Run for Item<T> { fn run() { Self::m_helper(); } }
        """)])

        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains("m_helper") }, [
            "<Item as Run>.run -> ?m_helper - added",
            "Item.plain -> ?m_helper - added"
        ])
    }

    /// `?Sized`, lifetimes, and bounds that both impls write the same way do not keep a `Self::` path from an
    /// inherent function.
    func testCommonImplBoundsDoNotBlockASelfPath() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Run { fn run(); }
        pub struct Wrap<T: ?Sized>(Box<T>);
        impl<T: ?Sized> Wrap<T> { fn w_helper() {} }
        impl<T: ?Sized> Run for Wrap<T> { fn run() { Self::w_helper(); } }
        pub struct Gen<T>(T);
        impl<T: Clone + Into<String>> Gen<T> { fn g_helper() {} }
        impl<T: Clone + Into<String>> Run for Gen<T> { fn run() { Self::g_helper(); } }
        pub struct Bounded<T>(T);
        impl<T: Send> Bounded<T> { fn b_helper() {} }
        impl<T: Send> Run for Bounded<T> { fn run() { Self::b_helper(); } }
        pub struct Lived<'a, T>(&'a T);
        impl<'a, T: 'a> Lived<'a, T> { fn l_helper() {} }
        impl<'a, T> Run for Lived<'a, T> { fn run() { Self::l_helper(); } }
        """)])

        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains(".run -> ") }, [
            "<Bounded as Run>.run -> Bounded.b_helper receiver added",
            "<Gen as Run>.run -> Gen.g_helper receiver added",
            "<Lived as Run>.run -> Lived.l_helper receiver added",
            "<Wrap as Run>.run -> Wrap.w_helper receiver added"
        ])
    }

    /// A bound the caller's impl lacks, or writes the same way for another trait, still leaves the path unresolved.
    /// A function's bound on its impl's parameter is met by that impl's own bound.
    func testAMissingImplBoundStillBlocksASelfPath() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        pub trait Run { fn run(); }
        pub struct Pick<T>(T);
        impl<T: Clone> Pick<T> { fn p_helper() {} }
        impl<T> Run for Pick<T> { fn run() { Self::p_helper(); } }
        pub struct Synced<T>(T);
        impl<T: Send> Synced<T> { fn y_helper() {} }
        impl<T: Sync> Run for Synced<T> { fn run() { Self::y_helper(); } }
        pub mod one { pub trait Marker {} }
        pub mod two { pub trait Marker {} }
        pub struct Split<T>(T);
        mod a {
            use crate::one::Marker;
            use crate::Split;
            impl<T: Marker> Split<T> { pub(crate) fn x_helper() {} }
        }
        mod b {
            use crate::two::Marker;
            use crate::{Run, Split};
            impl<T: Marker> Run for Split<T> { fn run() { Self::x_helper(); } }
        }
        pub struct Same<T>(T);
        impl<T: Clone> Same<T> {
            fn s_helper() where T: Clone {}
            fn plain() { Self::s_helper(); }
        }
        """)])

        XCTAssertEqual(callEdges(in: report.callGraph).filter { $0.contains("_helper") }, [
            "<Pick as Run>.run -> ?p_helper - added",
            "<Synced as Run>.run -> ?y_helper - added",
            "Same.plain -> Same.s_helper receiver added",
            "b.<Split as Run>.run -> ?x_helper - added"
        ])
    }
}
