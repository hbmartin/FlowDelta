@testable import FlowDeltaCore
import Foundation
import XCTest

/// Which crate root owns a file that an explicit `mod` declares and that Cargo's layout would also make a target.
final class PR78RustModuleTests: XCTestCase {
    private func index(_ sources: [String: String]) -> RustModules.Index {
        RustModules.Index(snapshots: sources.map {
            SourceSnapshot(path: $0.key, revision: RevisionIdentity("r"), language: .rust, text: $0.value)
        })
    }

    /// An explicit `mod` beats an inferred test root, whether the declaring root's path is shorter or longer than
    /// the declared file's.
    func testExplicitModuleClaimsAnInferredTestRootWhateverThePathLengths() {
        for (root, name) in [("tests/a.rs", "helpers"), ("tests/integration.rs", "b")] {
            let child = "tests/\(name).rs"
            let modules = index([root: "mod \(name);\nfn run() {}", child: "pub fn hit() {}"])
            XCTAssertEqual(modules.modules(at: child), [.init(crate: root, path: [name])], child)
            XCTAssertEqual(modules.modules(at: root), [.init(crate: root, path: [])], root)
        }
    }

    /// A root claimed only by a root that is itself claimed stands alone once its claimant becomes a module, and two
    /// roots that declare each other both stay roots.
    func testClaimedRootsThatNoRemainingRootReachesStayRoots() {
        let chain = index([
            "tests/a.rs": "mod b;",
            "tests/b.rs": "mod c;",
            "tests/c.rs": "pub fn hit() {}"
        ])
        XCTAssertEqual(chain.modules(at: "tests/b.rs"), [.init(crate: "tests/a.rs", path: ["b"])])
        XCTAssertEqual(chain.modules(at: "tests/c.rs"), [.init(crate: "tests/c.rs", path: [])])

        let cycle = index(["tests/a.rs": "mod b;", "tests/b.rs": "mod a;"])
        XCTAssertEqual(cycle.modules(at: "tests/a.rs"), [
            .init(crate: "tests/a.rs", path: []), .init(crate: "tests/b.rs", path: ["a"])
        ])
        XCTAssertEqual(cycle.modules(at: "tests/b.rs"), [
            .init(crate: "tests/b.rs", path: []), .init(crate: "tests/a.rs", path: ["b"])
        ])
    }

    func testRestoredRootClaimsItsOwnProvisionalChildren() {
        let modules = index([
            "tests/a.rs": "mod b;",
            "tests/b.rs": "mod c;",
            "tests/b/c.rs": "fn alternate() {}",
            "tests/c.rs": "mod d;",
            "tests/d.rs": "fn hit() {}"
        ])
        XCTAssertEqual(modules.modules(at: "tests/c.rs"), [.init(crate: "tests/c.rs", path: [])])
        XCTAssertEqual(modules.modules(at: "tests/d.rs"), [.init(crate: "tests/c.rs", path: ["d"])])
        XCTAssertEqual(modules.modules(at: "tests/b/c.rs"), [.init(crate: "tests/a.rs", path: ["b", "c"])])
    }

}
