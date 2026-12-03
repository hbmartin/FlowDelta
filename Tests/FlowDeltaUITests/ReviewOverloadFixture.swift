import FlowDeltaAnalysis
import FlowDeltaCore
@testable import FlowDeltaUI

/// The path of the overload fixture's file.
let overloadFixturePath = "Sources/Make.swift"

/// A review of two `make()` overloads that differ only in their return type, so their function deltas share an ID.
/// Each gains its own early exit.
func makeOverloadReport() throws -> RevisionFlowDeltaReport {
    let old = """
    func make() -> Int {
        let value = 1
        return value
    }

    func make() -> String {
        let value = "a"
        return value
    }

    """
    let new = """
    func make() -> Int {
        if flag { return 0 }
        let value = 1
        return value
    }

    func make() -> String {
        guard ready else { return "" }
        let value = "a"
        return value
    }

    """
    let base = RevisionIdentity("base")
    let target = RevisionIdentity("target")
    return try FlowDeltaAnalyzer().analyze(RevisionComparison(
        base: base,
        target: target,
        files: [FileComparison(
            old: SourceSnapshot(path: overloadFixturePath, revision: base, language: .swift, text: old),
            new: SourceSnapshot(path: overloadFixturePath, revision: target, language: .swift, text: new)
        )]
    ))
}

/// The triage rows of the overload fixture's two functions.
@MainActor
func overloadRows(in view: FlowDeltaReviewView) -> [Int] {
    (0 ..< view.triageRowCount).filter { row in
        view.rows[row].entity?.function?.displayName.hasPrefix("make") == true
    }
}
