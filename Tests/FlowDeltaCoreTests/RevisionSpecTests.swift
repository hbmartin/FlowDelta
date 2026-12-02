import FlowDeltaCore
import Foundation
import XCTest

final class RevisionSpecTests: XCTestCase {
    func testParseRangeForms() throws {
        XCTAssertEqual(RevisionSpec.parseRange("main..feature"), .commits("main", "feature"))
        XCTAssertEqual(RevisionSpec.parseRange("v1.0..v1.1"), .commits("v1.0", "v1.1"))
        XCTAssertEqual(RevisionSpec.parseRange("HEAD~2.."), .commits("HEAD~2", "HEAD"))
        XCTAssertEqual(RevisionSpec.parseRange("..feature"), .commits("HEAD", "feature"))
        XCTAssertEqual(
            RevisionSpec.parseRange("main...feature"),
            try RevisionSpec(base: .mergeBase("main", "feature"), target: .commit("feature"))
        )
        XCTAssertEqual(
            RevisionSpec.parseRange("main..."),
            try RevisionSpec(base: .mergeBase("main", "HEAD"), target: .commit("HEAD"))
        )
        XCTAssertEqual(
            RevisionSpec.parseRange("...feature"),
            try RevisionSpec(base: .mergeBase("HEAD", "feature"), target: .commit("feature"))
        )
        for text in ["main", "", "..", "...", "a..b..c", "a...b...c", "a....b", "a..b...c"] {
            XCTAssertNil(RevisionSpec.parseRange(text), text)
        }
    }

    func testRevisionSpecRejectsInvalidPairs() throws {
        let commit = RevisionEndpoint.commit("HEAD")
        let mergeBase = RevisionEndpoint.mergeBase("main", "HEAD")
        let invalid: [(RevisionEndpoint, RevisionEndpoint)] = [
            (.index, .index),
            (.index, commit),
            (.index, mergeBase),
            (.workingTree, .workingTree),
            (.workingTree, .index),
            (.workingTree, commit),
            (.workingTree, mergeBase)
        ]
        for (base, target) in invalid {
            XCTAssertThrowsError(try RevisionSpec(base: base, target: target)) { error in
                XCTAssertEqual(error as? RevisionSpecError, .unsupportedComparison(base: base, target: target))
                XCTAssertFalse((error as? RevisionSpecError)?.description.isEmpty ?? true)
            }
        }
        let valid: [(RevisionEndpoint, RevisionEndpoint)] = [
            (commit, commit),
            (commit, mergeBase),
            (commit, .index),
            (commit, .workingTree),
            (mergeBase, commit),
            (mergeBase, .index),
            (mergeBase, .workingTree),
            (.index, .workingTree)
        ]
        for (base, target) in valid {
            let spec = try RevisionSpec(base: base, target: target)
            XCTAssertEqual(spec.base, base)
            XCTAssertEqual(spec.target, target)
        }
        XCTAssertEqual(RevisionSpec.commits("a", "b").base, .commit("a"))
        XCTAssertEqual(RevisionSpec.commits("a", "b").target, .commit("b"))
    }

    func testRevisionSpecRoundTripsAndDecodingValidatesThePair() throws {
        let spec = try RevisionSpec(base: .mergeBase("main", "feature"), target: .workingTree)
        let data = try JSONEncoder().encode(spec)
        XCTAssertEqual(try JSONDecoder().decode(RevisionSpec.self, from: data), spec)

        let invalid = [
            #"{"base":{"workingTree":{}},"target":{"index":{}}}"#: "base",
            #"{"base":{"index":{}},"target":{"index":{}}}"#: "target"
        ]
        for (json, key) in invalid {
            XCTAssertThrowsError(try JSONDecoder().decode(RevisionSpec.self, from: Data(json.utf8))) { error in
                guard case let DecodingError.dataCorrupted(context)? = error as? DecodingError else {
                    return XCTFail("Expected corrupted data, got \(error)")
                }
                XCTAssertEqual(context.codingPath.map(\.stringValue), [key])
                XCTAssertTrue(context.debugDescription.hasPrefix("Cannot compare"), context.debugDescription)
            }
        }
    }

    func testIndexAndWorkingTreeIdentitiesAreFixedNames() {
        XCTAssertEqual(RevisionIdentity.index.value, "INDEX")
        XCTAssertEqual(RevisionIdentity.workingTree.value, "WORKTREE")
    }
}
