@testable import FlowDeltaCore
import XCTest

/// Failed-file tracking, error lists and stack plans tell apart two files whose paths differ only in how an accent is
/// composed, as git does, though Swift takes their paths for one string.
final class PR107PathIdentityCoreTests: XCTestCase {
    /// The folder `café` with its accent decomposed, and with it precomposed.
    private let decomposed = "cafe\u{301}"
    private let precomposed = "caf\u{e9}"
    private let base = RevisionIdentity("base")
    private let target = RevisionIdentity("target")

    // MARK: Failed files

    /// A failure reported for one spelling of a path marks that file alone, and the rename that ends at the other
    /// spelling stays verified on both of its sides.
    func testAFailureMarksOnlyTheFileOfItsSpelling() {
        let renamed = file(old: "old.swift", new: "\(precomposed)/A.swift")
        let failure = error(at: "\(decomposed)/A.swift")

        let failures = FailedAnalysisFiles(files: [renamed], diagnostics: [failure])

        XCTAssertTrue(failures.contains(path: "\(decomposed)/A.swift"))
        XCTAssertFalse(failures.contains(path: "\(precomposed)/A.swift"))
        XCTAssertFalse(failures.contains(path: "old.swift"))
        XCTAssertFalse(failures.contains(renamed))
        let marked = FailedAnalysisFiles(files: [renamed], diagnostics: [error(at: "\(precomposed)/A.swift")])
        XCTAssertTrue(marked.contains(path: "old.swift"))
    }

    /// A file that failed in one of two reports leaves the change of the file at the other spelling of its path
    /// known, and each failed file gets its own note.
    func testAnUnanalyzedFileLeavesItsTwinsChangesKnown() {
        let failed = file(old: "\(decomposed)/A.swift", new: "\(decomposed)/A.swift", failing: true)
        let healthy = file(old: "\(precomposed)/A.swift", new: "\(precomposed)/A.swift")
        let alsoFailed = file(old: "\(precomposed)/A.swift", new: "\(precomposed)/A.swift", failing: true)
        let first = RevisionFlowDeltaReport(base: base, target: target, files: [failed, healthy])
        let second = RevisionFlowDeltaReport(base: base, target: target, files: [healthy, alsoFailed])

        let unanalyzed = UnanalyzedFiles(first, first)
        let change = EntityChange(kind: .added, old: nil, new: entity(at: "\(precomposed)/A.swift"), confidence: nil)
        XCTAssertFalse(unanalyzed.contains(change))
        let notes = UnanalyzedFiles(first, second)
            .notes(reports: ("first", "second", "both")) { path, report in "\(path) in \(report)" }
        XCTAssertEqual(notes.map(\.message), ["\(decomposed)/A.swift in first", "\(precomposed)/A.swift in second"])
        XCTAssertEqual(notes.compactMap(\.path).map { $0.utf8.starts(with: decomposed.utf8) }, [true, false])
    }

    /// Two files that fail with errors alike, but for paths spelled two ways, list two errors.
    func testErrorsOfEachSpellingAreListedApart() {
        let errors = [error(at: "\(decomposed)/A.swift"), error(at: "\(precomposed)/A.swift")]
        let report = RevisionFlowDeltaReport(base: base, target: target, files: [], diagnostics: errors)

        XCTAssertEqual(report.analysisErrors(labeled: "Run").count, 2)
    }

    // MARK: Support

    private func file(old: String?, new: String?, failing: Bool = false) -> FileFlowDelta {
        FileFlowDelta(
            comparison: FileComparison(
                old: old.map { SourceSnapshot(path: $0, revision: base, language: .swift, text: "") },
                new: new.map { SourceSnapshot(path: $0, revision: target, language: .swift, text: "") }
            ),
            entityChanges: [],
            functionDeltas: [],
            diagnostics: failing ? [error(at: new ?? old ?? "")] : []
        )
    }

    /// The error of a file whose analysis failed as a whole, with one message whatever its path.
    private func error(at path: String) -> AnalysisDiagnostic {
        AnalysisDiagnostic(severity: .error, code: .resourceLimit, message: "Source limit was reached.", path: path)
    }

    private func entity(at path: String) -> SourceEntity {
        let start = SourceLocation(utf8Offset: 0, utf16Offset: 0, line: 0, utf16Column: 0)
        let range = SourceRange(start: start, end: start)
        return SourceEntity(
            id: StableID(namespace: "entity", components: [path, "f"]),
            kind: .function,
            name: "f",
            qualifiedName: "f()",
            path: path,
            range: range,
            body: SyntaxNode(id: StableID(namespace: "body", components: [path]), kind: "block", range: range, text: "")
        )
    }
}

/// Models that order, compare and read files by path tell apart two paths that differ only in how an accent is
/// composed.
final class PR107PathModelTests: XCTestCase {
    private let decomposed = "cafe\u{301}/a.swift"
    private let precomposed = "caf\u{e9}/a.swift"
    private let base = RevisionIdentity("base")

    /// Files whose paths differ only in how an accent is composed come in the order of their paths' bytes, whatever
    /// order they were given in, after files whose paths sort before theirs as strings.
    func testTwinFilesSortByTheirPathsBytes() {
        let files = [precomposed, decomposed, "b.swift", "a.swift"].map { path in
            FileComparison(old: snapshot(path), new: snapshot(path))
        }

        let comparison = RevisionComparison(base: base, target: base, files: files)
        let report = RevisionFlowDeltaReport(
            base: base,
            target: base,
            files: files.reversed().map { FileFlowDelta(comparison: $0, entityChanges: [], functionDeltas: []) }
        )

        let expected = ["a.swift", "b.swift", decomposed, precomposed].map(bytes)
        XCTAssertEqual(comparison.files.map { bytes($0.path) }, expected)
        XCTAssertEqual(report.files.map { bytes($0.path) }, expected)
    }

    /// Two snapshots of one text at paths that differ only in how an accent is composed are two snapshots.
    func testSnapshotsAtTwinPathsDiffer() {
        XCTAssertNotEqual(snapshot(decomposed), snapshot(precomposed))
        XCTAssertEqual(Set([snapshot(decomposed), snapshot(precomposed), snapshot(decomposed)]).count, 2)
    }

    /// A diff that holds the patches of both files gives each file the hunks of its own patch.
    func testEachTwinFileReadsTheHunksOfItsOwnPatch() throws {
        let diff = [decomposed, precomposed].enumerated().flatMap { index, path in
            [
                "diff --git a/\(path) b/\(path)", "--- a/\(path)", "+++ b/\(path)",
                "@@ -\(1 + 6 * index) +\(1 + 6 * index) @@", "-a", "+b"
            ]
        }.joined(separator: "\n") + "\n"
        let patches = try UnifiedDiffParser().parse(diff)

        let hunks = UnifiedFilePatch.hunks(in: patches, oldPath: precomposed, newPath: precomposed)

        XCTAssertEqual(hunks.map(\.newLines.start), [7])
    }

    /// The scopes of readers in files whose paths differ only in how an accent is composed are two scopes, so a set
    /// of the files that define a type keeps both.
    func testMemberScopesOfTwinFilesDiffer() {
        let scopes = [decomposed, precomposed, decomposed].map { path in
            MemberScope(path: path, family: .script, side: .target, typePath: ["Cart"])
        }

        XCTAssertNotEqual(scopes[0], scopes[1])
        XCTAssertEqual(scopes[0], scopes[2])
        XCTAssertEqual(Set(scopes).count, 2)
    }

    private func snapshot(_ path: String) -> SourceSnapshot {
        SourceSnapshot(path: path, revision: base, language: .swift, text: "let x = 1\n")
    }

    private func bytes(_ path: String) -> [UInt8] {
        Array(path.utf8)
    }
}
