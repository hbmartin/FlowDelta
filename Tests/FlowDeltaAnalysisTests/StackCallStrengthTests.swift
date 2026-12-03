import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// Stack plans of analyzed sources whose callee changes its interface outside its declaration header.
final class StackCallStrengthTests: XCTestCase {
    private typealias Source = (path: String, language: SourceLanguage, old: String, new: String)

    func testAProtocolRequirementWhoseResultChangesLandsBeforeTheExtensionThatCallsIt() throws {
        // A requirement has no body, so its header has no tokens and the new result type shows only in its text.
        // Landing the caller first would leave `?? 0` on a value that is not optional, or, the other way around,
        // return an optional where `Int` is expected.
        let report = try analyze([
            (
                "Store.swift",
                .swift,
                "protocol Store {\n    func load(id: Int) throws -> Int?\n}\n",
                "protocol Store {\n    func load(id: Int) throws -> Int\n}\n"
            ),
            (
                "Store+Total.swift",
                .swift,
                "extension Store {\n    func total() throws -> Int {\n        try load(id: 1) ?? 0\n    }\n}\n",
                "extension Store {\n    func total() throws -> Int {\n        try load(id: 1)\n    }\n}\n"
            )
        ])
        let load = try changedID("load", in: report)
        let total = try changedID("total", in: report)

        assertLandsFirst(load, before: total, in: FlowStackPlanner.plan(report))
    }

    func testATypeScriptCalleeWhoseInferredResultChangesLandsBeforeItsCaller() throws {
        // `count` declares no result type, so its header stays the same while the type it returns changes.
        let report = try analyze([
            (
                "count.ts",
                .typescript,
                "export function count() {\n  return 1;\n}\n",
                "export function count() {\n  return \"1\";\n}\n"
            ),
            (
                "a-total.ts",
                .typescript,
                "import { count } from \"./count\";\n\nexport function total() {\n  return count() + 1;\n}\n",
                "import { count } from \"./count\";\n\nexport function total() {\n  return count().length;\n}\n"
            )
        ])
        let count = try changedID("count", in: report)
        let total = try changedID("total", in: report)

        assertLandsFirst(count, before: total, in: FlowStackPlanner.plan(report))
    }

    /// Asserts that the callee's slice lands before the caller's, through a required call edge. Without the edge the
    /// caller's file, which comes first by path, would land first.
    private func assertLandsFirst(
        _ callee: StableID,
        before caller: StableID,
        in plan: FlowStackPlan,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let calleeSlice = plan.slices.firstIndex { $0.members.contains { $0.id == callee } }
        let callerSlice = plan.slices.firstIndex { $0.members.contains { $0.id == caller } }
        XCTAssertNotNil(calleeSlice, file: file, line: line)
        XCTAssertNotEqual(calleeSlice, callerSlice, file: file, line: line)
        XCTAssertLessThan(calleeSlice ?? .max, callerSlice ?? .min, file: file, line: line)
        let call = FlowStackDependency(prerequisite: callee, dependent: caller, reason: .call)
        XCTAssertTrue(
            plan.edges.contains { $0.strength == .required && $0.dependencies.contains(call) },
            "\(plan.edges)",
            file: file,
            line: line
        )
    }

    /// The analyzed report of files that change between a base and a target, without concerns, so that each file
    /// is a slice of its own and only the planner's edges order them.
    private func analyze(_ sources: [Source]) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: base,
            target: target,
            files: sources.map { source in
                FileComparison(
                    old: SourceSnapshot(path: source.path, revision: base, language: source.language, text: source.old),
                    new: SourceSnapshot(
                        path: source.path,
                        revision: target,
                        language: source.language,
                        text: source.new
                    )
                )
            }
        )).with(concerns: nil)
    }

    private func changedID(_ name: String, in report: RevisionFlowDeltaReport) throws -> StableID {
        try XCTUnwrap(
            report.entityChanges.first { $0.kind != .unchanged && ($0.new ?? $0.old)?.name == name }?.entityID,
            name
        )
    }
}
