@testable import FlowDeltaGit
import Foundation
import XCTest

/// Follow-up to the review of #110: a few globs are compared with the listed paths directly, in one pass that copies
/// no path, rather than through an index of every path, copied and sorted, and more globs through an index of only
/// the paths they could select. Each way finds the same changes.
final class PR110GlobScanTests: XCTestCase {
    /// A change of `oldPath` to `newPath`, either of which can be missing.
    private static func change(_ oldPath: String?, _ newPath: String?) -> GitRawChange {
        GitRawChange(
            oldMode: oldPath == nil ? "000000" : "100644",
            newMode: newPath == nil ? "000000" : "100644",
            oldObjectID: fakeObjectA,
            newObjectID: fakeObjectB,
            oldPath: oldPath,
            newPath: newPath
        )
    }

    /// Which of `changes` share a glob pathspec, found directly, through an index, and as the scan chooses.
    private static func shares(_ changes: [GitRawChange], listed: [GitRawChange]) -> (direct: [Bool], index: [Bool]) {
        let direct = GitRawDiff.notingSharedGlobPathspecs(in: changes, listed: listed, directGlobs: .max)
        let index = GitRawDiff.notingSharedGlobPathspecs(in: changes, listed: listed, directGlobs: 0)
        return (direct.map(\.sharesGlobPathspec), index.map(\.sharesGlobPathspec))
    }

    /// Whether the glob of one of the paths of `change` outside ASCII selects another path of `listed`, found by
    /// comparing it with every path: one of as many bytes that agrees with it, one that reads as its pattern does,
    /// or one under a directory of that name when one of the change's own paths lies there too.
    private static func sharesGlobPathspec(_ change: GitRawChange, listed: [GitRawChange]) -> Bool {
        let own = change.pathArguments.map { Array($0.utf8) }
        let paths = listed.flatMap { [$0.oldPath, $0.newPath].compactMap(\.self) }.map { Array($0.utf8) }
        return change.pathArguments.filter { !GitPath.isASCII($0) }.contains { path in
            let pattern = Array(GitPath.globPattern(path).utf8)
            let directory = pattern + [UInt8(ascii: "/")]
            let holdsOwn = own.contains { $0.starts(with: directory) }
            return paths.contains { other in
                guard !own.contains(other) else { return false }
                return GitPath.globSelects(Array(path.utf8), other) || other == pattern
                    || (holdsOwn && other.starts(with: directory))
            }
        }
    }

    /// Paths of ASCII, accents, slashes and the characters a glob escapes, among them changes moved under a directory
    /// named as their glob's pattern and paths that read as a pattern or lie under one, beside paths of other byte
    /// counts: the direct comparison, the index and a comparison of each glob with every path agree.
    func testComparingGlobsDirectlyAgreesWithTheIndex() {
        let parts = ["a", "b", "/", "?", "*", "\\", "[", "\u{E9}", "\u{E8}", "e\u{301}", "??", "\u{1F600}"]
        var state: UInt64 = 0x2545_F491_4F6C_DD1D
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        func path() -> String {
            (0 ..< 1 + next(5)).map { _ in parts[next(parts.count)] }.joined()
        }
        var found = (shared: 0, alone: 0, holding: 0)
        for round in 0 ..< 60 {
            var changes: [GitRawChange] = (0 ..< 1 + next(24)).map { _ in
                let old = path()
                return switch next(5) {
                case 0: Self.change(nil, old)
                case 1: Self.change(old, nil)
                case 2: Self.change(old, old)
                // A file moved into a directory named as its glob's pattern, whose diff keeps that directory.
                case 3: Self.change(old, GitPath.globPattern(old) + "/" + path())
                default: Self.change(old, path())
                }
            }
            let others = (0 ..< next(40)).map { _ in
                let base = changes[next(changes.count)].pathArguments.first ?? path()
                let pattern = GitPath.globPattern(base)
                return switch next(5) {
                case 0: Self.change(nil, pattern)
                case 1: Self.change(pattern + "/" + path(), nil)
                case 2: Self.change(nil, base + "x")
                default: Self.change(nil, path())
                }
            }
            for index in changes.indices.reversed() {
                changes.swapAt(index, next(index + 1))
            }
            let listed = changes + others
            let (direct, index) = Self.shares(changes, listed: listed)
            let expected = changes.map { Self.sharesGlobPathspec($0, listed: listed) }

            XCTAssertEqual(direct, expected, "round \(round)")
            XCTAssertEqual(index, expected, "round \(round)")
            found.shared += expected.count(where: \.self)
            found.alone += expected.count { !$0 }
            found.holding += changes.count { change in
                change.pathArguments.contains { path in
                    !GitPath.isASCII(path) && GitPath.globDirectoryHolds(path, oneOf: change.pathArguments)
                }
            }
        }
        XCTAssertGreaterThan(found.shared, 50)
        XCTAssertGreaterThan(found.alone, 50)
        XCTAssertGreaterThan(found.holding, 20)
    }

    /// One file named outside ASCII among many other paths, of its byte count or not: the scan compares its glob
    /// with them directly and finds the one path the glob selects, wherever it is listed, as the index does.
    func testAFewGlobsFindTheOnePathTheySelectAmongManyOthers() {
        let cafe = Self.change("Data/assets/Ca\u{E9}00.swift", "Data/assets/Ca\u{E9}00.swift")
        let others = (0 ..< 5000).map { index in Self.change(nil, "Data/assets/\(1_000_000 + index).json") }
        let selected = Self.change("Data/assets/Ca\u{E8}00.swift", nil)
        for position in [0, 2500, 5000] {
            var listed = [cafe] + others
            listed.insert(selected, at: position)
            let noted = GitRawDiff.notingSharedGlobPathspecs(in: [cafe], listed: listed)
            XCTAssertEqual(noted.map(\.sharesGlobPathspec), [true], "at \(position)")
            XCTAssertEqual(Self.shares([cafe], listed: listed).index, [true], "at \(position)")
        }
        XCTAssertEqual(
            GitRawDiff.notingSharedGlobPathspecs(in: [cafe], listed: [cafe] + others)
                .map(\.sharesGlobPathspec),
            [false]
        )
    }

    #if canImport(ObjectiveC)
        /// A path bridged from an `NSString`, whose bytes may not lie in one piece, is compared as a native one is.
        func testABridgedPathIsComparedByItsBytes() {
            let cafe = Self.change("Caf\u{E9}.swift", "Caf\u{E9}.swift")
            for (other, shares) in [("Caf\u{E8}.swift", true), ("Caf??.swift", true), ("Cafe\u{301}.swift", false)] {
                let bridged = NSString(string: other) as String
                let listed = [cafe, Self.change(nil, bridged)]
                let (direct, index) = Self.shares([cafe], listed: listed)
                XCTAssertEqual(direct, [shares], other)
                XCTAssertEqual(index, [shares], other)
            }
        }
    #endif
}
