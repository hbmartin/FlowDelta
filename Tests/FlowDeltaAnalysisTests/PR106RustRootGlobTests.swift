@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust 2015 paths that start with `::` and name a module that a glob of the crate root brings in, after PR #106: what
/// a glob's source declares or imports in the type namespace shadows what its own globs bring in, the reads of one
/// query are settled once, and a saved context that records no visibility for a module still reaches it.
final class PR106RustRootGlobTests: XCTestCase, RustResolutionFixtures {
    /// `left` declares a private item of the type namespace named `x`, which shadows the module `x` that its glob of
    /// `imp` brings in, so the root's glob of `left` brings in no `x`, and the named import of `::x::helper` and the
    /// glob of `::x` reach only `right::x::helper`, as Cargo runs them.
    func testAnItemOfTheTypeNamespaceShadowsTheModuleThatItsSourceGlobs() throws {
        for item in [
            "struct x;",
            "struct x { field: u8 }",
            "enum x {}",
            "union x { field: u8 }",
            "trait x {}",
            "type x = u8;"
        ] {
            let report = try analyzeRust([
                "src/lib.rs": """
                use ::left::*;
                use ::right::*;
                mod left {
                    \(item)
                    mod imp { pub mod x { pub fn helper() {} } }
                    pub use self::imp::*;
                }
                mod right {
                    pub mod x { pub fn helper() {} }
                }
                \(Self.callers)
                """
            ], editions: ["src": 2015])
            XCTAssertEqual(
                callEdges(in: report, from: ["globbed.call", "named.call"]),
                ["globbed.call -> right.x.helper direct added", "named.call -> right.x.helper direct added"],
                item
            )
        }
    }

    /// `left`'s import of `x` binds only a function, a constant or a static, which leaves the type namespace to the
    /// module `x` that its glob of `imp` brings in, whether the import is `pub` or not. The root's glob of `left` so
    /// brings that module in, and the named import, the glob and the direct path through `::x` reach its `helper`, as
    /// Cargo runs them. Where `values` declares a module `x` beside its function, the import binds both, and its
    /// module shadows the glob's.
    func testAnImportThatBindsOnlyAValueLeavesTheModuleToItsSourcesGlob() throws {
        let variants = [
            ("pub use self::values::x;", "pub fn x() {}", "imp"),
            ("use self::values::x;", "pub const x: u8 = 0;", "imp"),
            ("pub use self::values::x;", "pub static x: u8 = 0;", "imp"),
            ("pub use self::values::value as x;", "pub fn value() {}", "imp"),
            ("pub use self::values::x;", "pub fn x() {} pub mod x { pub fn helper() {} }", "values")
        ]
        for (binding, value, reached) in variants {
            let report = try analyzeRust([
                "src/lib.rs": """
                use ::left::*;
                mod left {
                    \(binding)
                    mod values { \(value) }
                    mod imp { pub mod x { pub fn helper() {} } }
                    pub use self::imp::*;
                }
                \(Self.callers)
                """
            ], editions: ["src": 2015])
            XCTAssertEqual(
                callEdges(in: report, from: Set(Self.callerNames)),
                Self.callerNames.map { "\($0) -> left.\(reached).x.helper direct added" },
                binding + " " + value
            )
        }
    }

    /// The unchanged `right.rs` declares `pub mod x;`, and only its declarations come with the revision. A comparison
    /// saved before the visibility of each `mod` item was recorded has none for `x`, and once read again, the root's
    /// glob of `right` still brings `x` in, so the named import, the glob and the direct path through `::x` stay
    /// direct calls to `right::x::helper`, as in the comparison as made now and as Cargo runs it.
    func testAModuleWithNoRecordedVisibilityStillReachesTheRoot() throws {
        var context = RustModules.RevisionContext()
        context.editions = ["src": 2015]
        context.modules["src/right.rs"] = RustModules.moduleDeclarations(in: "pub mod x;\n")
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let files = [
            ("src/lib.rs", "use ::right::*;\nmod right;\n" + Self.callers),
            ("src/right/x.rs", "pub fn helper() {}\n")
        ]
        let comparison = RevisionComparison(base: base, target: target, files: files.map { path, text in
            FileComparison(
                old: SourceSnapshot(path: path, revision: base, language: .rust, text: "")
                    .with(rustRevisionContext: context),
                new: SourceSnapshot(path: path, revision: target, language: .rust, text: text)
                    .with(rustRevisionContext: context)
            )
        })
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(comparison)))
        XCTAssertTrue(Self.removeModuleVisibilities(from: &saved))
        let earlier = try JSONDecoder().decode(
            RevisionComparison.self, from: JSONSerialization.data(withJSONObject: saved)
        )
        XCTAssertNil(earlier.files.first?.new?.rustRevisionContext?.modules["src/right.rs"]?.moduleVisibilities)
        for reread in [comparison, earlier] {
            let report = try FlowDeltaAnalyzer().analyze(reread)
            XCTAssertEqual(
                callEdges(in: report, from: Set(Self.callerNames)),
                Self.callerNames.map { "\($0) -> helper direct added" }
            )
        }
    }

    /// The callers of `helper` through `::x` that the tests share: a named import of `::x::helper`, a glob of `::x`
    /// and a direct path.
    private static let callers = """
    mod named {
        use ::x::helper;
        pub fn call() { helper() }
    }
    mod globbed {
        use ::x::*;
        pub fn call() { helper() }
    }
    mod direct {
        pub fn call() { ::x::helper() }
    }
    """

    /// The names of the callers in `callers`, in the order that `callEdges(in:from:)` sorts their edges.
    private static let callerNames = ["direct.call", "globbed.call", "named.call"]

    /// Removes every `moduleVisibilities` field from decoded JSON, as an earlier encoding left it out, and returns
    /// whether there was one.
    private static func removeModuleVisibilities(from json: inout Any) -> Bool {
        var removed = false
        if var object = json as? [String: Any] {
            removed = object.removeValue(forKey: "moduleVisibilities") != nil
            for key in object.keys {
                if var value = object[key] {
                    removed = removeModuleVisibilities(from: &value) || removed
                    object[key] = value
                }
            }
            json = object
        } else if var array = json as? [Any] {
            for index in array.indices {
                removed = removeModuleVisibilities(from: &array[index]) || removed
            }
            json = array
        }
        return removed
    }
}
