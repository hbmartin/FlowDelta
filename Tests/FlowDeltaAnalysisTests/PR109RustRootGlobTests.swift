@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Rust 2015 paths that start with `::` and name a module that a glob of the crate root brings in, after PR #109.
final class PR109RustRootGlobTests: XCTestCase, RustResolutionFixtures {
    /// In Rust 2015 the bare `use values::x;` in `left` names the crate root's `values::x`, a function and, only with
    /// the feature `hide`, a type alias, rather than `left`'s own `values::x`, a struct. Without the feature the import
    /// binds only the function, so `left`'s glob of `imp` brings in its module `x`, and the root's glob of `left`
    /// brings that in. The named import, the glob and the direct path of `::x`, which compile only without the
    /// feature, so call `left::imp::x::helper`, as a Cargo run asserts. With the feature the import binds the alias as
    /// well, which shadows `left`'s module `x`, and Cargo finds no `x` at the root. Whether the alias is there is not
    /// known, so the import is read as where it is not, and all three reach `left::imp::x`.
    func testABareImportOfATypeThatAConfigurationMayRemoveLeavesTheGlobbedModuleToTheRoot() throws {
        let report = try analyzeRust(["src/lib.rs": """
        use ::left::*;
        \(Self.values)
        mod left {
            use values::x;
            mod values { pub struct x {} }
            mod imp { pub mod x { pub fn helper() {} } }
            pub use self::imp::*;
        }
        \(Self.callers)
        """], editions: ["src": 2015])
        XCTAssertEqual(callEdges(in: report, from: ["direct.call", "globbed.call", "named.call"]), [
            "direct.call -> left.imp.x.helper direct added",
            "globbed.call -> left.imp.x.helper direct added",
            "named.call -> left.imp.x.helper direct added"
        ])
    }

    /// The bare `use values::x;` in `left` names the crate root's function `values::x` and, only with the feature
    /// `hide`, its type alias, and the root globs `right`, which declares a module `x`, only with the feature too.
    /// Without the feature the import binds only the function, `left`'s glob of `imp` brings in its module `x`, and
    /// the named import, the glob and the direct path of `::x`, which compile only then, call `left::imp::x::helper`,
    /// as a Cargo run asserts. With the feature the alias shadows `left`'s module `x`, and the root's glob of `right`
    /// brings in `right::x`, as Cargo's run with `--features hide` asserts. Configuration predicates are not
    /// evaluated, so both globs may bring `x` in, and neither caller has an edge rather than one to `right::x`, which
    /// is there only where they are not.
    func testAGlobThatAConfigurationMayShadowLeavesNoEdgeToAnotherGlobsModule() throws {
        let report = try analyzeRust(["src/lib.rs": """
        use ::left::*;
        #[cfg(feature = "hide")]
        use ::right::*;
        \(Self.values)
        mod left {
            use values::x;
            mod imp { pub mod x { pub fn helper() {} } }
            pub use self::imp::*;
        }
        #[cfg(feature = "hide")]
        mod right {
            pub mod x { pub fn helper() {} }
        }
        \(Self.callers)
        """], editions: ["src": 2015])
        XCTAssertEqual(callEdges(in: report, from: ["direct.call", "globbed.call", "named.call"]), [
            "direct.call -> ?helper - added", "globbed.call -> ?helper - added", "named.call -> ?helper - added"
        ])
    }

    /// The crate root's `values`, whose `x` is a function and, only with the feature `hide`, a type alias.
    private static let values = """
    mod values {
        pub fn x() {}
        #[cfg(feature = "hide")]
        pub type x = ();
    }
    """

    /// The callers of `helper` through `::x`, each compiled only without the feature `hide`: a named import of
    /// `::x::helper`, a glob of `::x` and a direct path.
    private static let callers = """
    #[cfg(not(feature = "hide"))]
    mod named {
        use ::x::helper;
        pub fn call() { helper() }
    }
    #[cfg(not(feature = "hide"))]
    mod globbed {
        use ::x::*;
        pub fn call() { helper() }
    }
    #[cfg(not(feature = "hide"))]
    mod direct {
        pub fn call() { ::x::helper() }
    }
    """
}
