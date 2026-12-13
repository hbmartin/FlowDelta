@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Which crate and module a Rust file and its `use` declarations name, when several crate roots share a directory,
/// a `use` sits in a nested module, an import shares its module's name, or a module shares its crate's name.
final class PR70RustModuleTests: XCTestCase {
    /// A file no changed `mod` tree reaches belongs to the crate root that declares its top module, so a library and a
    /// binary changed together still let the library's modules call each other and the library's root.
    func testOrphanModuleJoinsTheRootThatDeclaresIt() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "pub mod cmd;\npub fn shared() {}\n"),
            ("src/main.rs", .rust, "", "fn main() {}\n"),
            ("src/cmd/a.rs", .rust, "", "pub fn start() { super::b::run(); crate::shared(); }\n"),
            ("src/cmd/b.rs", .rust, "", "pub fn run() {}\n")
        ])
        XCTAssertEqual(callEdges(in: report, from: ["start"]), [
            "start -> run direct added", "start -> shared direct added"
        ])
    }

    /// When no root declares the file's top module, the file joins every root of its directory, and a call resolves
    /// only where they all agree.
    func testOrphanModuleNoRootDeclaresJoinsEveryRoot() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "pub fn shared() {}\n"),
            ("src/main.rs", .rust, "", "pub fn shared() {}\nfn main() {}\n"),
            ("src/cmd/a.rs", .rust, "", "pub fn start() { super::b::run(); crate::shared(); }\n"),
            ("src/cmd/b.rs", .rust, "", "pub fn run() {}\n")
        ])
        XCTAssertEqual(callEdges(in: report, from: ["start"]), [
            "start -> ?shared - added", "start -> run direct added"
        ])
    }

    /// As in Rust 2018, a `use` path or glob in a nested module starts in that module, not at the crate root, even when
    /// the crate root declares a module of the same name.
    func testNestedUseStartsInItsOwnModule() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod tcp { pub fn connect() {} }
        mod h { pub fn go() {} }
        mod net {
            mod tcp { pub fn connect() {} }
            use tcp::connect;
            fn dial() { connect(); }
        }
        mod globbed {
            mod h { pub fn go() {} }
            use h::*;
            fn f() { go(); }
        }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["net.dial", "globbed.f"]), [
            "globbed.f -> globbed.h.go direct added", "net.dial -> net.tcp.connect direct added"
        ])
    }

    /// The same for a module file and its child file, beside a crate-root file of the child's name.
    func testNestedModuleFileUseStartsInItsOwnModule() throws {
        let report = try analyzeMembers([
            ("src/tcp.rs", .rust, "", "pub fn connect() {}\n"),
            ("src/net/mod.rs", .rust, "", "mod tcp;\nuse tcp::connect;\npub fn dial() { connect(); }\n"),
            ("src/net/tcp.rs", .rust, "", "pub fn connect() {}\n")
        ])
        XCTAssertEqual(directPaths(in: report), ["src/net/mod.rs -> src/net/tcp.rs"])
    }

    /// A crate's own name is not another crate: a module of that name in a nested `use` resolves in the module, and a
    /// path through an unchanged module of that name never falls back to the crate's root.
    func testOwnCrateNameIsNotAnotherCrate() throws {
        let report = try analyzeMembers([
            ("crates/config/src/lib.rs", .rust, "", """
            mod config;
            pub fn load() {}
            fn run() { config::load(); }
            mod outer {
                mod config { pub fn load() {} }
                use config::load;
                fn run() { load(); }
            }
            """),
            ("crates/app/src/main.rs", .rust, "", """
            use ::config::load;
            fn main() { load(); }
            fn absolute() { ::config::load(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["run", "outer.run", "main", "absolute"]), [
            "absolute -> load direct added",
            "main -> load direct added",
            "outer.run -> outer.config.load direct added",
            "run -> ?load - added"
        ])
    }

    /// A `use` that imports an item named like its own module expands once: the bare name calls the item and a path
    /// through the name calls into the module. Aliases that name each other still resolve nothing.
    func testImportNamedLikeItsModuleExpandsOnce() throws {
        let report = try analyzeMembers([("src/lib.rs", .rust, "", """
        mod parse { pub fn parse() {} pub fn helper() {} }
        pub use parse::parse;
        use second as first;
        use first as second;
        fn run() { parse(); parse::helper(); }
        fn loops() { first::go(); }
        """)])
        XCTAssertEqual(callEdges(in: report, from: ["run", "loops"]), [
            "loops -> ?go - added", "run -> parse.helper direct added", "run -> parse.parse direct added"
        ])
    }

    func testAbsoluteSameHeadAliasReachesTheImportedModule() throws {
        let report = try analyzeMembers([
            ("crates/dep/src/lib.rs", .rust, "", """
            pub fn hit() {}
            pub mod nested { pub fn hit() {} }
            """),
            ("app/src/main.rs", .rust, "", """
            use ::dep::nested as dep;
            fn main() { dep::hit(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["main"]), ["main -> nested.hit direct added"])
    }

    func testADeclaredLocalModuleDoesNotResolveThroughAnUnrelatedLibrary() throws {
        let report = try analyzeMembers([
            ("src/lib.rs", .rust, "", "pub fn hit() {}"),
            ("src/main.rs", .rust, "", """
            mod local;
            use local::hit;
            fn main() { hit(); }
            """)
        ])
        XCTAssertEqual(callEdges(in: report, from: ["main"]), ["main -> ?hit - added"])
    }

    /// Each direct edge as `caller path -> callee path`, sorted.
    private func directPaths(in report: RevisionFlowDeltaReport) -> [String] {
        let graph = report.callGraph
        let nodes = Dictionary(graph?.nodes.map { ($0.id, $0) } ?? [], uniquingKeysWith: { first, _ in first })
        return (graph?.edges ?? []).compactMap { edge in
            guard edge.resolution == .direct, let from = nodes[edge.caller]?.path, let to = nodes[edge.callee]?.path
            else { return nil }
            return "\(from) -> \(to)"
        }.sorted()
    }
}
