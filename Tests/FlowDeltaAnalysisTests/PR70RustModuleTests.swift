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
}
