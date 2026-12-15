import FlowDeltaCore
import FlowDeltaExport
import Foundation
import XCTest

final class RustRevisionTests: XCTestCase {
    func testOddCargoTextBudgetLeavesNinetyFiveNearbyReads() throws {
        for farCount in [94, 95] {
            let fixture = try temporaryGitFixture()
            try writeRustExamples(in: fixture, count: farCount)
            let src = "crates/inner/src/"
            try fixture.write("""
            [package]
            name = "nearby"
            edition = "2021"
            [lib]
            path = "src/entry.rs"
            """, to: "crates/inner/Cargo.toml")
            let helpers = (0 ..< 94).map { String(format: "a%03d", $0) }
            for helper in helpers {
                try fixture.write("", to: src + helper + ".rs")
            }
            try fixture.write(
                helpers.map { "#[path = \"\($0).rs\"] mod \($0);\n" }.joined()
                    + "pub mod calling;\n#[path = \"bridge.rs\"] pub mod bridge;",
                to: src + "entry.rs"
            )
            try fixture.write("#[path = \"changed.rs\"] pub mod renamed;", to: src + "bridge.rs")
            try assertCargoEdge(in: fixture, calling: "crate::bridge::renamed::hit()", file: #filePath, line: #line)
        }
    }

    func testLateFarCargoExampleRecoversItsDirectCallEdge() throws {
        let fixture = try temporaryGitFixture()
        try writeRustExamples(in: fixture, count: 105, extra: "[[example]]\nname = \"zzz\"\n")
        try writeInnerPackage(in: fixture)
        try fixture.write("""
        #[path = "../crates/inner/src/calling.rs"] pub mod calling;
        #[path = "../crates/inner/src/changed.rs"] pub mod loaded;
        fn main() {}
        """, to: "examples/zzz.rs")
        try assertCargoEdge(in: fixture, calling: "crate::loaded::hit()", file: #filePath, line: #line)
    }

    func testFarExplicitBridgeRunsBeforeOrdinaryChildren() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write("""
        [package]
        name = "outer"
        edition = "2021"
        [lib]
        path = "custom/entry.rs"
        """, to: "Cargo.toml")
        try writeInnerPackage(in: fixture)
        let siblings = (0 ..< 190).map { String(format: "e%03d", $0) }
        for sibling in siblings {
            try fixture.write("", to: "custom/" + sibling + ".rs")
        }
        try fixture.write(
            siblings.map { "mod \($0);\n" }.joined()
                + "#[path = \"zzz.rs\"] pub mod bridge;",
            to: "custom/entry.rs"
        )
        try fixture.write("""
        #[path = "../crates/inner/src/calling.rs"] pub mod calling;
        #[path = "../crates/inner/src/changed.rs"] pub mod loaded;
        """, to: "custom/zzz.rs")
        try assertCargoEdge(in: fixture, calling: "crate::bridge::loaded::hit()", file: #filePath, line: #line)
    }

    private func writeRustExamples(in fixture: GitFixture, count: Int, extra: String = "") throws {
        let examples = (0 ..< count).map { String(format: "e%03d", $0) }
        try fixture.write(
            "[package]\nname = \"outer\"\nedition = \"2021\"\n"
                + examples.map { "[[example]]\nname = \"\($0)\"\n" }.joined() + extra,
            to: "Cargo.toml"
        )
        for name in examples {
            try fixture.write("fn main() {}", to: "examples/" + name + ".rs")
        }
    }

    private func writeInnerPackage(in fixture: GitFixture) throws {
        try fixture.write("[package]\nname = \"inner\"\nedition = \"2021\"", to: "crates/inner/Cargo.toml")
        try fixture.write("", to: "crates/inner/src/lib.rs")
    }

    private func assertCargoEdge(
        in fixture: GitFixture, calling expression: String, file: StaticString, line: UInt
    ) throws {
        let caller = "crates/inner/src/calling.rs"
        let callee = "crates/inner/src/changed.rs"
        for value in [1, 2] {
            try fixture.write("pub fn caller() -> u8 { \(expression) + \(value) }", to: caller)
            try fixture.write("pub fn hit() -> u8 { \(value) }", to: callee)
            try fixture.commit("revision \(value)")
        }
        let graph = try XCTUnwrap(fixture.report(["HEAD~1"]).callGraph, file: file, line: line)
        let byID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let direct = graph.edges.contains { edge in
            edge.resolution == .direct && byID[edge.caller]?.path == caller && byID[edge.callee]?.path == callee
        }
        XCTAssertTrue(direct, file: file, line: line)
    }

    func testMacroOnlyChangeTripsTheBehavioralGate() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write("fn run() { let value = stringify!(a+b); consume(value); }", to: "src/lib.rs")
        try fixture.commit("base")
        try fixture.write("fn run() { let value = stringify!(a/* note */+b); consume(value); }", to: "src/lib.rs")
        try fixture.commit("target")
        let result = fixture.run(["analyze", "--noise", "hide-formatting", "--fail-on", "behavioral", "HEAD~1"])
        XCTAssertEqual(result.status, 2, result.error)
    }

    func testRevisionReadsUnchangedLibraryRootAndManifest() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write("[package]\nname = \"my-pkg\"\n", to: "Cargo.toml")
        try fixture.write("pub mod cart;\n", to: "src/lib.rs")
        try fixture.write("pub mod nested;\n", to: "src/cart/mod.rs")
        try fixture.write("pub fn run() -> usize { 1 }\n", to: "src/cart/nested.rs")
        try fixture.write("fn main() {}\n", to: "src/main.rs")
        try fixture.commit("base")
        try fixture.write("pub fn run() -> usize { 2 }\n", to: "src/cart/nested.rs")
        try fixture.write("fn main() { my_pkg::cart::nested::run(); }\n", to: "src/main.rs")
        try fixture.commit("target")

        let report = try fixture.report(["HEAD~1"])
        let graph = try XCTUnwrap(report.callGraph)
        let byID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let edge = try XCTUnwrap(graph.edges.first { byID[$0.caller]?.name == "main()" })
        XCTAssertEqual(edge.resolution, .direct)
        XCTAssertEqual(byID[edge.callee]?.path, "src/cart/nested.rs")
        XCTAssertEqual(Set(report.files.compactMap { $0.comparison.new?.path }), ["src/main.rs", "src/cart/nested.rs"])
    }

    func testCargoTargetsUnderAnAncestorNamedSrcSeeTheirLibrary() throws {
        let fixture = try temporaryGitFixture()
        let package = "src/workspace/pkg"
        let library = package + "/src/lib.rs"
        try fixture.write("[package]\nname = \"sample\"\n", to: package + "/Cargo.toml")
        try fixture.write("pub struct Cart; impl Cart { pub fn total(&self) -> usize { 1 } }", to: library)
        let targets = ["tests/api.rs", "examples/demo.rs", "benches/throughput.rs"]
        for target in targets {
            try fixture.write("fn run() {}", to: package + "/" + target)
        }
        try fixture.commit("base")
        try fixture.write("pub struct Cart; impl Cart { pub fn total(&self) -> usize { 2 } }", to: library)
        for target in targets {
            try fixture.write(
                "use sample::Cart; fn run() { let cart: Cart = Cart; cart.total(); }",
                to: package + "/" + target
            )
        }
        try fixture.commit("target")
        let graph = try XCTUnwrap(fixture.report(["HEAD~1"]).callGraph)
        let byID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let receiverPaths = graph.edges.compactMap { edge -> String? in
            guard edge.resolution == .receiver, byID[edge.callee]?.path == library else { return nil }
            return byID[edge.caller]?.path
        }
        XCTAssertEqual(Set(receiverPaths), Set(targets.map { package + "/" + $0 }))
    }

    func testNestedCargoNamesAreSourceModulesThroughUnchangedParents() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write("[package]\nname = \"sample\"\n", to: "pkg/Cargo.toml")
        try fixture.write("mod domain; fn probe() {}", to: "pkg/src/lib.rs")
        try fixture.write("pub mod tests; pub mod examples; pub mod benches;", to: "pkg/src/domain/mod.rs")
        let modules = ["tests", "examples", "benches"]
        for module in modules {
            try fixture.write("pub fn hit() -> usize { 1 }", to: "pkg/src/domain/\(module)/mod.rs")
        }
        try fixture.commit("base")
        for module in modules {
            try fixture.write("pub fn hit() -> usize { 2 }", to: "pkg/src/domain/\(module)/mod.rs")
        }
        try fixture.write("""
        mod domain;
        fn probe() {
            crate::domain::tests::hit();
            crate::domain::examples::hit();
            crate::domain::benches::hit();
        }
        """, to: "pkg/src/lib.rs")
        try fixture.commit("target")

        let graph = try XCTUnwrap(fixture.report(["HEAD~1"]).callGraph)
        let byID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let paths = graph.edges.compactMap { edge -> String? in
            guard byID[edge.caller]?.name == "probe()", edge.resolution == .direct else { return nil }
            return byID[edge.callee]?.path
        }
        XCTAssertEqual(Set(paths), Set(modules.map { "pkg/src/domain/\($0)/mod.rs" }))
    }

    func testLongRustMatchHasOnlyItsSequentialPaths() throws {
        let fixture = try temporaryGitFixture()
        func source(_ value: Int) -> String {
            let arms = (0 ..< 150).map { "\($0) => \($0 == 72 ? value : $0)," }.joined(separator: "\n")
            return "fn choose(n: usize) -> usize { match n { \(arms) _ => 151, } }"
        }
        try fixture.write(source(72), to: "src/lib.rs")
        try fixture.commit("base")
        try fixture.write(source(152), to: "src/lib.rs")
        try fixture.commit("target")
        let result = fixture.run(["paths", "--format", "json", "--limit", "200", "HEAD~1"])
        XCTAssertEqual(result.status, 0, result.error)
        let report = try decode(FlowPathDeltaReport.self, from: result.output)
        let delta = try XCTUnwrap(report.functions.first)
        XCTAssertEqual(delta.pathCounts.old, 151)
        XCTAssertEqual(delta.pathCounts.new, 151)
        XCTAssertFalse(delta.truncated)
    }

    func testRustProjectionCyclesFinishInABoundedProcess() throws {
        let fixture = try temporaryGitFixture()
        try fixture.write("fn placeholder() {}", to: "src/lib.rs")
        try fixture.commit("base")
        try fixture.write("""
        pub struct Plain;
        pub struct Generic<T>(T);
        pub struct Pair<X, Y>(X, Y);
        pub trait Twice { type Item; }
        impl Twice for Plain { type Item = <Pair<<Plain as Twice>::Item, <Plain as Twice>::Item> as Twice>::Item; }
        impl<T> Twice for Generic<T> {
            type Item = <Pair<<Generic<T> as Twice>::Item, <Generic<T> as Twice>::Item> as Twice>::Item;
        }
        impl<T> Twice for Pair<T, T> { type Item = T; }
        fn plain() { <Plain as Twice>::Item::load(); }
        fn generic() { <Generic<u8> as Twice>::Item::load(); }
        """, to: "src/lib.rs")
        try fixture.commit("cyclic projections")
        let output = fixture.directory.appending(path: "report.json")
        let testLocations = [
            Bundle(for: Self.self).bundleURL,
            URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        ]
        let candidates = testLocations.flatMap { start in
            (0 ..< 5).reduce(into: [start]) { parents, _ in
                if let location = parents.last {
                    parents.append(location.deletingLastPathComponent())
                }
            }.map { $0.appending(path: "flowdelta") }
        }
        let executable = try XCTUnwrap(
            candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) },
            "Expected a built flowdelta CLI beside the test bundle"
        )
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = fixture.directory
        process.environment = fixture.environment
        process.arguments = ["analyze", "HEAD~1", "HEAD", "--format", "json", "--output", output.path]
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        guard done.wait(timeout: .now() + .seconds(15)) == .success else {
            if process.isRunning {
                process.terminate()
            }
            XCTFail("Rust projection lookup exceeded its test deadline")
            return
        }
        XCTAssertEqual(process.terminationStatus, 0)
        let report = try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: Data(contentsOf: output)).report
        let graph = try XCTUnwrap(report.callGraph)
        let nodes = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let unresolved = graph.edges.compactMap { edge -> String? in
            guard let target = nodes[edge.callee], target.external, target.name == "load" else { return nil }
            return nodes[edge.caller]?.name
        }
        XCTAssertEqual(Set(unresolved), ["generic()", "plain()"])
    }
}
