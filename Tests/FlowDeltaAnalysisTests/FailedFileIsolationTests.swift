@testable import FlowDeltaAnalysis
import FlowDeltaCore
import XCTest

/// A file whose analysis fails on either side leaves nothing of itself in the call graph, the member references it
/// is read from or the concerns: only its error diagnostic remains.
final class FailedFileIsolationTests: XCTestCase {
    func testAFailedFileLeavesNoTraceInTheCallGraphOrConcerns() throws {
        // Deep.swift's `caller` calls `helper` in Helper.swift on both sides, and Deep.swift aliases Inventory as
        // Store, which Shop.swift's `refill` calls through. Its target nests 5,000 calls, so it fails there.
        let nested = String(repeating: "f(", count: 5000) + "1" + String(repeating: ")", count: 5000)
        let comparison = Self.comparison([
            ("Deep.swift", Self.deep("1"), Self.deep(nested)),
            ("Helper.swift", "func helper(_ x: Int) -> Int { x }\n", "func helper(_ x: Int) -> Int { x + 1 }\n"),
            (
                "Inventory.swift",
                "enum Inventory {\n    static func restock() -> Int { 1 }\n}\n",
                "enum Inventory {\n    static func restock() -> Int { 2 }\n}\n"
            ),
            ("Shop.swift", "func refill() -> Int { 0 }\n", "func refill() -> Int { Store.restock() }\n")
        ])

        let report = try FlowDeltaAnalyzer().analyze(comparison)

        let deep = try XCTUnwrap(report.files.first { $0.comparison.path == "Deep.swift" })
        XCTAssertEqual(deep.entityChanges, [])
        XCTAssertEqual(deep.functionDeltas, [])
        XCTAssertEqual(deep.diagnostics.map(\.code), [.resourceLimit])
        XCTAssertEqual(report.diagnostics, deep.diagnostics)
        let graph = try XCTUnwrap(report.callGraph)
        let callables = Set(graph.nodes.filter { !$0.external }.map(\.name))
        XCTAssertEqual(callables, ["helper(_ x: Int)", "Inventory.restock()", "refill()"])
        XCTAssertFalse(graph.nodes.contains { $0.path == "Deep.swift" }, "\(graph.nodes)")
        let names = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0.name) })
        let edges = graph.edges.map { "\(names[$0.caller] ?? "?") -> \(names[$0.callee] ?? "?")" }
        // Without Deep.swift's alias, Store names no type, so `refill` calls the external `restock`.
        XCTAssertEqual(edges, ["refill() -> restock"])
        XCTAssertEqual(graph.edges.map(\.resolution), [nil])
        let changed = Dictionary(
            report.entityChanges.compactMap { change in change.entityID.map { ($0, change) } },
            uniquingKeysWith: { first, _ in first }
        )
        let members = (report.concerns ?? []).flatMap(\.memberIDs)
        XCTAssertFalse(members.isEmpty)
        for member in members {
            let change = try XCTUnwrap(changed[member], "\(member)")
            XCTAssertNotEqual(change.new?.path ?? change.old?.path, "Deep.swift")
        }
    }

    func testAFailedFilesAliasOrdersNoStackSlice() throws {
        // Shop.swift's `refill` starts using the member that Inventory.swift adds, through Deep.swift's alias.
        let nested = String(repeating: "f(", count: 5000) + "1" + String(repeating: ")", count: 5000)
        let files = { (deep: String) in
            Self.comparison([
                ("Deep.swift", Self.deep("1"), Self.deep(deep)),
                ("Helper.swift", "func helper(_ x: Int) -> Int { x }\n", "func helper(_ x: Int) -> Int { x }\n"),
                (
                    "Inventory.swift",
                    "enum Inventory {\n    static var stock: Int { 1 }\n}\n",
                    "enum Inventory {\n    static var stock: Int { 1 }\n}\n\n"
                        + "extension Inventory {\n    static var restock: Int { 2 }\n}\n"
                ),
                ("Shop.swift", "func refill() -> Int { 0 }\n", "func refill() -> Int { Store.restock }\n")
            ])
        }

        let analyzed = try FlowStackPlanner.plan(FlowDeltaAnalyzer().analyze(files("2")))
        let report = try FlowDeltaAnalyzer().analyze(files(nested))
        let failed = FlowStackPlanner.plan(report)
        XCTAssertEqual(try HeuristicConcernGrouper().regroupedConcerns(for: report), report.concerns)

        let reasons = { (plan: FlowStackPlan) in plan.edges.flatMap(\.dependencies).map(\.reason) }
        let slices = { (plan: FlowStackPlan) in plan.slices.map { $0.members.map(\.qualifiedName) } }
        // Through the alias, the grouper puts the extension and its user in one concern.
        XCTAssertEqual(slices(analyzed), [["caller()"], ["Inventory", "refill()"]])
        // Without Deep.swift, nothing links them, and its alias must not order their slices either.
        XCTAssertEqual(slices(failed), [[], ["Inventory"], ["refill()"]])
        XCTAssertEqual(reasons(failed), [])
        XCTAssertEqual(failed.slices.first?.title, "Unanalyzed changes in `Deep.swift`")
        XCTAssertEqual(failed.slices.first?.members, [])
    }

    func testALegacyFailedRenameDiscardsMovedEntitiesAndTheirSavedEvidence() throws {
        let comparison = Self.comparison([
            ("Old.swift", "func stale() -> Int { 0 }", "func stale() -> Int { 1 }"),
            ("Healthy.swift", "func keep() -> Int { 0 }", "func keep() -> Int { 2 }")
        ])
        let analyzed = try FlowDeltaAnalyzer().analyze(comparison)
        let stale = try XCTUnwrap(analyzed.files.first { $0.path == "Old.swift" })
        let healthy = try XCTUnwrap(analyzed.files.first { $0.path == "Healthy.swift" })
        let old = try XCTUnwrap(stale.entityChanges.first?.old)
        let target = try XCTUnwrap(healthy.entityChanges.first?.new)
        let moved = EntityChange(kind: .moved, old: old, new: target, confidence: nil)
        let renamed = SourceSnapshot(path: "Renamed.swift", revision: analyzed.target, language: .swift, text: "?")
        let failure = AnalysisDiagnostic(
            severity: .error, code: .resourceLimit, message: "Source limit was reached.", path: renamed.path
        )
        let broken = FileFlowDelta(
            comparison: FileComparison(old: stale.comparison.old, new: renamed),
            entityChanges: stale.entityChanges,
            functionDeltas: stale.functionDeltas
        )
        let legacy = FileFlowDelta(
            comparison: healthy.comparison,
            entityChanges: healthy.entityChanges + [moved],
            functionDeltas: healthy.functionDeltas
        )
        let staleCall = CallGraphNode(id: CallGraphNode.stableID(for: moved), name: "stale()", state: .modified)
        let healthyCall = try XCTUnwrap(analyzed.callGraph?.nodes.first { $0.path == healthy.path })
        let graph = CallGraph(
            nodes: [staleCall, healthyCall], edges: [CallGraphEdge(
                caller: healthyCall.id,
                callee: staleCall.id,
                state: .added
            )]
        )
        let report = RevisionFlowDeltaReport(
            base: analyzed.base,
            target: analyzed.target,
            files: [broken, legacy],
            callGraph: graph,
            diagnostics: [failure],
            concerns: nil,
            concernTypeScopes: [
                stale.path: [old.body.id.rawValue: ["T"]],
                healthy.path: [target.body.id.rawValue: ["T"]]
            ],
            concernScopeVersion: RevisionFlowDeltaReport.currentConcernScopeVersion
        )

        let failures = FailedAnalysisFiles(files: report.files, diagnostics: report.diagnostics)
        let filtered = failures.forRegrouping(report)
        XCTAssertTrue(failures.contains(path: stale.path))
        XCTAssertTrue(failures.contains(path: renamed.path))
        XCTAssertEqual(filtered.entityChanges, healthy.entityChanges)
        XCTAssertEqual(filtered.callGraph, CallGraph(nodes: [healthyCall], edges: []))
        XCTAssertEqual(filtered.concernTypeScopes, [healthy.path: [:]])
        XCTAssertEqual(try HeuristicConcernGrouper().regroupedConcerns(for: report).count, 1)
    }

    func testSavedRenameWithAReportOnlyFailureCannotOrderSlicesThroughItsAlias() throws {
        let analyzed = try FlowDeltaAnalyzer().analyze(Self.comparison([
            ("Alias.swift", "typealias Store = Inventory", "typealias Store = Inventory\n// alias artifact"),
            ("Inventory.swift", "enum Inventory {}", "enum Inventory { static var restock: Int { 2 } }"),
            ("Shop.swift", "func refill() -> Int { 0 }", "func refill() -> Int { Store.restock }")
        ]))
        let alias = try XCTUnwrap(analyzed.files.first { $0.path == "Alias.swift" })
        let renamed = SourceSnapshot(
            path: "Renamed.swift", revision: analyzed.target, language: .swift, text: "typealias Store = Inventory"
        )
        let renamedAlias = FileFlowDelta(
            comparison: FileComparison(old: alias.comparison.old, new: renamed),
            entityChanges: alias.entityChanges,
            functionDeltas: []
        )
        let files = analyzed.files.filter { $0.path != alias.path } + [renamedAlias]
        let healthy = RevisionFlowDeltaReport(base: analyzed.base, target: analyzed.target, files: files)
        XCTAssertEqual(FlowStackPlanner.plan(healthy).edges.flatMap(\.dependencies).map(\.reason), [.member])

        let failed = RevisionFlowDeltaReport(
            base: analyzed.base, target: analyzed.target, files: files, diagnostics: [
                AnalysisDiagnostic(severity: .error, code: .resourceLimit, message: "Unanalyzed", path: alias.path)
            ]
        )
        let decoded = try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: JSONEncoder().encode(failed))
        let plan = FlowStackPlanner.plan(decoded)

        XCTAssertTrue(plan.edges.isEmpty)
        XCTAssertEqual(plan.slices.filter { $0.isUnanalyzed == true }.map(\.title), [
            "Unanalyzed changes in `Renamed.swift`"
        ])
    }

    /// Deep.swift, whose `caller` passes `argument` to `helper`.
    private static func deep(_ argument: String) -> String {
        "typealias Store = Inventory\n\nfunc f(_ x: Int) -> Int { x }\n\nfunc caller() -> Int { helper(\(argument)) }\n"
    }

    /// A comparison of Swift files, each given by its path and its base and target text.
    private static func comparison(_ files: [(path: String, old: String, new: String)]) -> RevisionComparison {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return RevisionComparison(base: base, target: target, files: files.map { file in
            FileComparison(
                old: SourceSnapshot(path: file.path, revision: base, language: .swift, text: file.old),
                new: SourceSnapshot(path: file.path, revision: target, language: .swift, text: file.new)
            )
        })
    }
}
