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

    /// Four modules that the root globs each re-export the same chain of nine aliases, so each alias reads the one
    /// before it through all four globs. Each alias is read once for the query, so the import of `::m9::helper`
    /// reaches `m0::helper` in moments, as Cargo runs it, rather than in a time that grows with the four globs to the
    /// power of the chain's length.
    func testAliasChainsThatEveryRootGlobReExportsAreReadOnce() throws {
        let hops = (1 ... 9).map { "    pub use ::m\($0 - 1) as m\($0);" }.joined(separator: "\n")
        let sources = ["a", "b", "c", "d"]
        let text = sources.map { "pub use ::\($0)::*;\n" }.joined()
            + "pub mod m0 { pub fn helper() {} }\n"
            + sources.map { "mod \($0) {\n\(hops)\n}\n" }.joined()
            + "mod sub {\n    use ::m9::helper;\n    pub fn call() { helper() }\n}\n"
        let start = Self.processorTime()
        let report = try analyzeRust(["src/lib.rs": text], editions: ["src": 2015])
        let elapsed = Self.processorTime() - start
        XCTAssertLessThan(elapsed, 2)
        XCTAssertEqual(callEdges(in: report, from: ["sub.call"]), ["sub.call -> m0.helper direct added"])
    }

    /// `a` re-exports the root's `z` as `w` and `b` the root's `w` as `z`, so each of the two reads the other through
    /// the root's globs, and `e` declares a module `z` that the root's glob of it brings in. Both `::w` and `::z` so
    /// name `e::z`, as Cargo builds them. A query that reads one of them reads the other through it with the first in
    /// progress, so the answer it reads on the way is cut short and does not settle, and each name is the same whether
    /// a query reads it alone or after the other.
    func testWhatAQuerySettlesDoesNotDependOnTheOrderItReadsIn() {
        var context = RustModules.RevisionContext()
        context.editions = ["src": 2015]
        let index = RustModules.Index(snapshots: [
            SourceSnapshot(path: "src/lib.rs", revision: RevisionIdentity("r"), language: .rust, text: """
            pub use ::a::*;
            pub use ::b::*;
            pub use ::e::*;
            mod a { pub use ::z as w; }
            mod b { pub use ::w as z; }
            mod e { pub mod z {} }
            mod sub {}
            """).with(rustRevisionContext: context)
        ])
        let reader = RustModules.Module(crate: "src/lib.rs", path: ["sub"])
        let names = ["w", "z"]
        let alone = names.map { index.qualifierModules([$0], from: reader, imports: [], absolute: true) }
        XCTAssertEqual(
            alone,
            [[.init(crate: "src/lib.rs", path: ["e", "z"])], [.init(crate: "src/lib.rs", path: ["e", "z"])]]
        )
        for order in [names, names.reversed()] {
            let reading = RustModules.RootReading()
            var together: [String: Set<RustModules.Module>] = [:]
            for name in order {
                together[name] = index.qualifierModules(
                    [name], from: reader, imports: [], absolute: true, reading: reading
                )
            }
            XCTAssertEqual(names.map { together[$0] ?? [] }, alone, order.joined(separator: " "))
        }
    }

    /// The unchanged `right.rs` declares `pub mod x;`, and only its declarations come with the revision. A revision
    /// context saved before the visibility of each `mod` item was recorded has none for `x`, and once the comparison
    /// is made again from it, the root's glob of `right` still brings `x` in, so the named import, the glob and the
    /// direct path through `::x` stay direct calls to `right::x::helper`, as with the context as saved now and as Cargo
    /// runs them.
    func testAModuleWithNoRecordedVisibilityStillReachesTheRoot() throws {
        var context = RustModules.RevisionContext()
        context.editions = ["src": 2015]
        context.modules["src/right.rs"] = RustModules.moduleDeclarations(in: "pub mod x;\n")
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(context)))
        XCTAssertTrue(Self.removeModuleVisibilities(from: &saved))
        let earlier = try JSONDecoder().decode(
            RustModules.RevisionContext.self, from: JSONSerialization.data(withJSONObject: saved)
        )
        XCTAssertNil(earlier.modules["src/right.rs"]?.moduleVisibilities)
        XCTAssertEqual(earlier.modules["src/right.rs"]?.declared, [["x"]])
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let files = [
            ("src/lib.rs", "use ::right::*;\nmod right;\n" + Self.callers),
            ("src/right/x.rs", "pub fn helper() {}\n")
        ]
        for revision in [context, earlier] {
            let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(
                base: base,
                target: target,
                files: files.map { path, text in
                    FileComparison(
                        old: SourceSnapshot(path: path, revision: base, language: .rust, text: "")
                            .with(rustRevisionContext: revision),
                        new: SourceSnapshot(path: path, revision: target, language: .rust, text: text)
                            .with(rustRevisionContext: revision)
                    )
                }
            ))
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

    /// The processor time that every thread of the test's process has run for, in seconds.
    private static func processorTime() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }
}
