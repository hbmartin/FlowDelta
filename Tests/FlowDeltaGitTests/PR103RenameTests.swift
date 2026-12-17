import FlowDeltaCore
@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-ups to the review of #103 for renamed files: `renameArguments` keeps its four-argument form.
final class PR103RenameTests: XCTestCase {
    private typealias Command = GitUnifiedDiffCommand

    /// A host that took `renameArguments` as a function of four arguments, by its four labels or as a callback of
    /// that type, no longer type-checked once the method gained its changed paths. The four-argument method is back,
    /// and forwards to the other with no changed paths.
    func testTheFourArgumentRenameArgumentsServesAsAMethodReference() throws {
        let labeled = Command.renameArguments(base:target:oldPath:newPath:)
        let callback: (Command.Side, Command.Side, String, String) throws -> [String] = Command.renameArguments
        let expected = try Command.renameArguments(
            base: .commit("1111"),
            target: .index,
            oldPath: "Old.swift",
            newPath: "New.swift",
            changedPaths: []
        )
        for function in [labeled, callback] {
            XCTAssertEqual(try function(.commit("1111"), .index, "Old.swift", "New.swift"), expected)
        }
        XCTAssertEqual(
            try Command.renameArguments(
                base: .commit("1111"),
                target: .index,
                oldPath: "Old.swift",
                newPath: "New.swift"
            ),
            expected
        )
    }
}
