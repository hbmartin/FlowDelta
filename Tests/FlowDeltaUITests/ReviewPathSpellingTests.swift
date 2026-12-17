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

    /// A removed function's node carries its base path, so in a file renamed only from one spelling of its path to
    /// the other, the node shows the base, which lies at that path.
    func testARemovedCallNodeShowsTheBaseOfAFileRenamedToItsOtherSpelling() throws {
        let report = try analyzeRename(
            from: "cafe\u{301}.swift",
            "func run() -> Int {\n    gone()\n}\n\nfunc gone() -> Int {\n    2\n}\n",
            to: "caf\u{e9}.swift",
            "func run() -> Int {\n    3\n}\n"
        )
        let comparison = try XCTUnwrap(report.files.first?.comparison)
        let (old, new) = try (XCTUnwrap(comparison.old), XCTUnwrap(comparison.new))
        let callGraph = try XCTUnwrap(report.callGraph)
        let gone = try XCTUnwrap(callGraph.nodes.first { $0.state == .removed })
        XCTAssertEqual(gone.path.map { Array($0.utf8) }, Array(old.path.utf8))
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.display(report)
        view.setPresentation(.calls)
        try view.selectTriageRow(XCTUnwrap((0 ..< view.triageRowCount).first { row in
            view.rows[row].entity?.function?.displayName.hasPrefix("run") == true
        }))
        XCTAssertEqual(view.sourceView.textView.string, new.text)
        XCTAssertNotNil(view.callNodesByID[gone.id])

        view.selectGraphNode(withStableID: gone.id.rawValue)

        XCTAssertEqual(view.sourceView.displayedPath.map { Array($0.utf8) }, Array(old.path.utf8))
        XCTAssertEqual(view.sourceView.textView.string, old.text)
        XCTAssertEqual(view.sourceView.displayedTitle, "Base call source")
    }

    /// A call node whose path names no file of the report leaves no other source in the pane.
    func testACallNodeOfNoFileClearsTheSourceShownBefore() throws {
        let report = try analyzeRename(
            from: "cafe\u{301}.swift",
            "func run() -> Int {\n    1\n}\n",
            to: "caf\u{e9}.swift",
            "func run() -> Int {\n    2\n}\n"
        )
        let function = try XCTUnwrap(report.functionDeltas.first)
        let run = CallGraphNode(
            id: StableID(rawValue: "run"),
            name: function.displayName,
            path: function.path,
            state: .modified
        )
        let elsewhere = CallGraphNode(
            id: StableID(rawValue: "elsewhere"),
            name: "elsewhere()",
            path: "elsewhere.swift",
            state: .modified
        )
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        view.display(replacingCallGraph(in: report, with: CallGraph(
            nodes: [run, elsewhere],
            edges: [CallGraphEdge(caller: run.id, callee: elsewhere.id, state: .added)]
        )))
        view.setPresentation(.calls)
        try view.selectTriageRow(XCTUnwrap((0 ..< view.triageRowCount).first { view.rows[$0].entity != nil }))
        view.selectGraphNode(withStableID: run.id.rawValue)
        XCTAssertEqual(view.sourceView.textView.string, "func run() -> Int {\n    2\n}\n")

        view.selectGraphNode(withStableID: elsewhere.id.rawValue)

        XCTAssertNil(view.sourceView.displayedPath)
        XCTAssertEqual(view.sourceView.textView.string, "Source unavailable")
        XCTAssertEqual(view.sourceView.displayedTitle, "Call source")
    }

    /// A removed flow node's range is the base's, so its location names the base's path, the file's other spelling.
    func testARemovedFlowNodesLocationNamesTheBasePath() throws {
        let report = try analyzeRename(
            from: "cafe\u{301}.swift",
            "func run(_ flag: Bool) -> Int {\n    if flag {\n        print(1)\n    }\n    return 2\n}\n",
            to: "caf\u{e9}.swift",
            "func run(_ flag: Bool) -> Int {\n    return 2\n}\n"
        )
        let view = FlowDeltaReviewView(frame: CGRect(x: 0, y: 0, width: 1280, height: 820))
        let pasteboard = RecordingReviewPasteboard()
        view.pasteboardWriter = pasteboard.write
        view.display(report)
        try view.selectTriageRow(XCTUnwrap((0 ..< view.triageRowCount).first { view.rows[$0].entity != nil }))
        let removed = try XCTUnwrap(view.sourceBackedNodeStableIDs.first { view.displayedNodeStates[$0] == .removed })
        let menu = try XCTUnwrap(view.contextMenu(forNodeWithStableID: removed))
        let copy = try XCTUnwrap(menu.items.first { $0.title == "Copy Location" })

        menu.performActionForItem(at: menu.index(of: copy))

        let location = try XCTUnwrap(pasteboard.contents)
        XCTAssertTrue(location.utf8.starts(with: "cafe\u{301}.swift:".utf8), location)
    }

    /// The analyzed report of one Swift file renamed from `oldPath` to `newPath`.
    private func analyzeRename(
        from oldPath: String,
        _ oldText: String,
        to newPath: String,
        _ newText: String
    ) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: base,
            target: target,
            files: [FileComparison(
                old: SourceSnapshot(path: oldPath, revision: base, language: .swift, text: oldText),
                new: SourceSnapshot(path: newPath, revision: target, language: .swift, text: newText)
            )]
        ))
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
