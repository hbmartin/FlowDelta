import AppKit
import FlowDeltaAnalysis
import FlowDeltaCore
@testable import FlowDeltaUI
import XCTest

/// A review tells apart the files at two spellings of one path, whose accent is composed two ways: a function's calls
/// start from its own node, and a call node or walkthrough step shows the source of its own file.
@MainActor
final class ReviewPathSpellingTests: XCTestCase {
    private let decomposed = "cafe\u{301}/a.py"
    private let precomposed = "caf\u{e9}/a.py"

    func testCallsStartFromTheFunctionsOwnNodeAndACallNodeShowsItsOwnFile() throws {
        let report = try analyze([
            (decomposed, "def run():\n    return 1\n", "def run():\n    return 2\n"),
            (precomposed, "def run():\n    return 3\n", "def run():\n    return 4\n\ndef helper():\n    return 5\n")
        ])
        let function = try XCTUnwrap(report.functionDeltas.first { ExactPath.isSame($0.path, as: decomposed) })
        let target = try XCTUnwrap(report.files.first { ExactPath.isSame($0.path, as: precomposed) }?.comparison.new)
        func node(_ id: String, _ name: String, _ path: String) -> CallGraphNode {
            CallGraphNode(id: StableID(rawValue: id), name: name, path: path, state: .modified)
        }
        let run = node("run", function.displayName, decomposed)
        let twin = node("twin", function.displayName, precomposed)
        let helper = node("helper", "helper()", precomposed)
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.display(replacingCallGraph(in: report, with: CallGraph(
            nodes: [run, twin, helper],
            edges: [CallGraphEdge(caller: run.id, callee: helper.id, state: .added)]
        )))
        view.setPresentation(.calls)

        try view.selectTriageRow(XCTUnwrap((0 ..< view.triageRowCount).first { row in
            view.rows[row].entity?.function.map { ExactPath.isSame($0.path, as: decomposed) } == true
        }))
        XCTAssertEqual(Set(view.callNodesByID.keys), [run.id, helper.id])
        view.selectGraphNode(withStableID: helper.id.rawValue)

        XCTAssertEqual(Array(view.sourceView.textView.string.utf8), Array(target.text.utf8))
        XCTAssertEqual(view.sourceView.displayedTitle, "Call source")
    }

    func testADeclarationStepShowsTheSourceOfItsOwnFile() throws {
        let report = try analyze([
            (decomposed, "limit = 1\n", "limit = 2\n"),
            (precomposed, "def load():\n    return 1\n", "async def load():\n    return 1\n")
        ])
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.display(report)
        try view.selectTriageRow(XCTUnwrap((0 ..< view.triageRowCount).first { row in
            view.rows[row].entity?.function?.displayName.hasPrefix("load") == true
        }))

        view.startWalkthrough()

        XCTAssertEqual(view.activeWalkthroughSteps.map(\.kind), [.declaration])
        XCTAssertEqual(view.sourceView.textView.string, "async def load():\n    return 1\n")
    }

    /// The analyzed report of Python files that keep their paths and change their text.
    private func analyze(_ files: [(path: String, old: String, new: String)]) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: base,
            target: target,
            files: files.map { file in
                FileComparison(
                    old: SourceSnapshot(path: file.path, revision: base, language: .python, text: file.old),
                    new: SourceSnapshot(path: file.path, revision: target, language: .python, text: file.new)
                )
            }
        ))
    }
}
