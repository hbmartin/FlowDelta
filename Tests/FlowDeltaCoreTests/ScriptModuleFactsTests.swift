@testable import FlowDeltaCore
import Foundation
import XCTest

final class ScriptModuleFactsTests: XCTestCase {
    func testSnapshotFactsAreSharedWithAttachedBarrelsAndExcludedFromEncoding() throws {
        let snapshot = SourceSnapshot(
            path: "entry.ts", revision: RevisionIdentity("target"), language: .typescript, text: "import './barrel';"
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let before = try encoder.encode(snapshot)
        let cache = try XCTUnwrap(snapshot.scriptFactsCache)
        var computations = 0
        cache.facts {
            computations += 1
            var facts = ScriptModuleFacts()
            if snapshot.text.contains("import") {
                facts.recordImport((MemberModuleImport(module: "./barrel"), .esModule))
            }
            return facts
        }
        let attached = snapshot.with(scriptModuleReexports: ["barrel.ts": [MemberModuleImport(module: "./other")]])
        XCTAssertTrue(attached.scriptFactsCache === cache)
        XCTAssertEqual(attached.scriptDependencies.map(\.module), ["./barrel"])
        cache.facts {
            computations += 1
            return nil
        }
        XCTAssertEqual(computations, 1)
        XCTAssertEqual(try encoder.encode(snapshot), before)

        let restored = try JSONDecoder().decode(SourceSnapshot.self, from: before)
        XCTAssertEqual(restored, snapshot)
        XCTAssertEqual(restored.hashValue, snapshot.hashValue)
        XCTAssertEqual(restored.scriptDependencies.map(\.module), ["./barrel"])
    }
}
