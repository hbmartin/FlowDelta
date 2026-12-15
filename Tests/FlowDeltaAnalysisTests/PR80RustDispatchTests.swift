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
}
