@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// Rust 2015 paths that start with `::` and name a module that a glob of the crate root brings in, after PR #103: a
/// glob reads only the modules its source exposes to the root, and one glob or named import of the root can read a
/// module that another of its globs brings in.
final class PR103RustRootGlobTests: XCTestCase, RustResolutionFixtures {
    /// The visibility of each `mod` item, inline or not, survives a saved revision context. An earlier encoding,
    /// which records none, still decodes, with every module's visibility unknown.
    func testModuleVisibilitiesSurviveSavedContext() throws {
        let text = "pub mod a {}\nmod b;\npub(crate) mod c { pub(super) mod d {} }\n"
        let facts = try XCTUnwrap(RustModules.moduleDeclarations(in: text))
        let decoded = try JSONDecoder().decode(RustModules.ModuleDeclarations.self, from: JSONEncoder().encode(facts))
        XCTAssertEqual(decoded, facts)
        XCTAssertEqual(Set(decoded.moduleVisibilities ?? []), [
            .init(path: ["a"], visibility: .unrestricted),
            .init(path: ["b"], visibility: .restricted(["self"])),
            .init(path: ["c"], visibility: .restricted(["crate"])),
            .init(path: ["c", "d"], visibility: .restricted(["super"]))
        ])
        let legacy = #"{"external":[["b"]],"declared":[["a"],["b"]]}"#
        let prior = try JSONDecoder().decode(RustModules.ModuleDeclarations.self, from: Data(legacy.utf8))
        XCTAssertNil(prior.moduleVisibilities)
    }
}
