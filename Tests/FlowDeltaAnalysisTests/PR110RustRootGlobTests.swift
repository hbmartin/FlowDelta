@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust 2015 paths that start with `::` and name a module that a glob of the crate root brings in, after PR #110.
final class PR110RustRootGlobTests: XCTestCase, RustResolutionFixtures {
    /// In Rust 2015 the bare `use values::io;` in `left` names the crate root's `values::io`, a function and, only
    /// with the feature `t`, a struct. Without the feature the import binds only the function, `left`'s glob of `imp`
    /// brings in its module `io`, and the root's glob of `left` brings that in, so the named import and the glob of
    /// `::io` call `left::imp::io::sink`, as `cargo check` of a deliberate type error finds `()`. With the feature
    /// the struct shadows `left`'s module `io`, and the root's glob of `std`, which no analyzed file declares, brings
    /// in `std::io`, so both call `std::io::sink`, as the same check finds `Sink`. Both configurations compile, so
    /// neither call has an edge to `left::imp::io::sink`.
    func testAnImportOfATypeThatAConfigurationMayAddShadowsTheGlobbedModuleForAGlobOutsideTheIndex() throws {
        let report = try analyzeRust(["src/lib.rs": """
        use left::*;
        #[cfg(feature = "t")]
        use std::*;
        \(Self.values)
        mod left {
            use values::io;
            mod imp { pub mod io { pub fn sink() {} } }
            pub use self::imp::*;
        }
        \(Self.callers)
        """], editions: ["src": 2015])
        XCTAssertEqual(callEdges(in: report, from: ["globbed.call", "named.call"]), [
            "globbed.call -> ?sink - added", "named.call -> ?sink - added"
        ])
    }

    /// `left` declares a struct `io` only with the feature `t`. Without the feature its glob of `imp` brings in the
    /// module `io`, and the named import and the glob of `::io` call `left::imp::io::sink`, as `cargo check` of a
    /// deliberate type error finds `()`. With the feature the struct shadows that module, and the root's glob of
    /// `std` brings in `std::io`, so both call `std::io::sink`, as the same check finds `Sink`. Neither call has an
    /// edge to `left::imp::io::sink`.
    func testATypeThatAConfigurationMayAddShadowsTheGlobbedModuleForAGlobOutsideTheIndex() throws {
        let report = try analyzeRust(["src/lib.rs": """
        use left::*;
        #[cfg(feature = "t")]
        use std::*;
        mod left {
            #[cfg(feature = "t")]
            struct io {}
            mod imp { pub mod io { pub fn sink() {} } }
            pub use self::imp::*;
        }
        \(Self.callers)
        """], editions: ["src": 2015])
        XCTAssertEqual(callEdges(in: report, from: ["globbed.call", "named.call"]), [
            "globbed.call -> ?sink - added", "named.call -> ?sink - added"
        ])
    }

    /// As in the first test, but the root globs `mid` rather than `std`, and `mid`, only with the feature `t`, globs
    /// `std` or re-exports `std::io`, either of which no analyzed file declares. Without the feature the named import
    /// and the glob of `::io` call `left::imp::io::sink`, and with it `std::io::sink`, as `cargo check` of a
    /// deliberate type error finds `()` and `Sink`. Neither call has an edge to `left::imp::io::sink`.
    func testAModuleThatARootGlobReadsMayBringInAModuleOutsideTheIndex() throws {
        for reexport in ["pub use std::*;", "pub use std::io;"] {
            let report = try analyzeRust(["src/lib.rs": """
            use left::*;
            use mid::*;
            \(Self.values)
            mod left {
                use values::io;
                mod imp { pub mod io { pub fn sink() {} } }
                pub use self::imp::*;
            }
            mod mid {
                #[cfg(feature = "t")]
                \(reexport)
            }
            \(Self.callers)
            """], editions: ["src": 2015])
            XCTAssertEqual(
                callEdges(in: report, from: ["globbed.call", "named.call"]),
                ["globbed.call -> ?sink - added", "named.call -> ?sink - added"],
                reexport
            )
        }
    }

    /// The first test's crate: the query settles the root's `io` as possibly shadowed, and gives no module for it
    /// when it reads it again, rather than reading it again or reading it as naming none.
    func testAPossiblyShadowedNameSettlesForTheQuery() {
        var context = RustModules.RevisionContext()
        context.editions = ["src": 2015]
        let index = RustModules.Index(snapshots: [
            SourceSnapshot(path: "src/lib.rs", revision: RevisionIdentity("r"), language: .rust, text: """
            use left::*;
            #[cfg(feature = "t")]
            use std::*;
            \(Self.values)
            mod left {
                use values::io;
                mod imp { pub mod io { pub fn sink() {} } }
                pub use self::imp::*;
            }
            mod sub {}
            """).with(rustRevisionContext: context)
        ])
        let reading = RustModules.RootReading()
        let root = RustModules.Module(crate: "src/lib.rs", path: [])
        let reader = RustModules.Module(crate: "src/lib.rs", path: ["sub"])
        let first = index.qualifierModules(["io"], from: reader, imports: [], absolute: true, reading: reading)
        let answer = reading.settled[.globbed(name: "io", root: root)]
        let again = index.qualifierModules(["io"], from: reader, imports: [], absolute: true, reading: reading)
        XCTAssertEqual(first, [])
        XCTAssertEqual(again, [])
        XCTAssertEqual(answer?.isPossiblyShadowed, true)
        XCTAssertEqual(answer?.shadowable, [.init(crate: "src/lib.rs", path: ["left", "imp", "io"])])
        XCTAssertEqual(reading.settled[.globbed(name: "io", root: root)], answer)
    }

    /// The root also globs `values`, whose private struct `io`, there only with the feature `t`, hides no module that
    /// a glob of `values` brings in, as `values` has none, and which the root's glob does not import. So in either
    /// configuration the root's `io` is `left::imp::io`, and the named import and the glob of `::io` call
    /// `left::imp::io::sink`, as `cargo check` of a deliberate type error finds `()` with and without the feature.
    func testATypeThatAConfigurationMayAddAndThatHidesNoModuleLeavesTheGlobbedModuleToTheRoot() throws {
        let report = try analyzeRust(["src/lib.rs": """
        use left::*;
        use values::*;
        mod values {
            pub fn io() {}
            #[cfg(feature = "t")]
            struct io {}
        }
        mod left {
            mod imp { pub mod io { pub fn sink() {} } }
            pub use self::imp::*;
        }
        \(Self.callers)
        """], editions: ["src": 2015])
        XCTAssertEqual(callEdges(in: report, from: ["globbed.call", "named.call"]), [
            "globbed.call -> left.imp.io.sink direct added", "named.call -> left.imp.io.sink direct added"
        ])
    }

    /// The crate root's `values`, whose `io` is a function and, only with the feature `t`, a struct.
    private static let values = """
    mod values {
        pub fn io() {}
        #[cfg(feature = "t")]
        pub struct io {}
    }
    """

    /// The callers of `sink` through the root's `io`, each compiled in either configuration: a named import of
    /// `::io::sink` and a glob of `::io`.
    private static let callers = """
    pub mod named {
        use ::io::sink;
        pub fn call() { let _ = sink(); }
    }
    pub mod globbed {
        use ::io::*;
        pub fn call() { let _ = sink(); }
    }
    """
}
