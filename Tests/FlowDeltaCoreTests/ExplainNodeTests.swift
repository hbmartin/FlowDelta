import FlowDeltaCore
import XCTest

/// What an explanation says about a node beyond its causes: how it matched, which noise policies hide it, the
/// slices it lies in, its coverage and changed paths, its concern and walkthrough steps, and its function.
final class ExplainNodeTests: XCTestCase {
    private func deltaID(_ name: String) -> StableID {
        ExplainFixture.deltaID(name)
    }

    private func explain(
        _ name: String,
        report: RevisionFlowDeltaReport = ExplainFixture.report(),
        options: FlowExplainOptions = .default
    ) throws -> FlowExplanation {
        try FlowExplainer(report: report, options: options).explain(.node(id: deltaID(name)))
    }

    func testNodeReportsItsStateMatchAndLocation() throws {
        let explanation = try explain("i")
        let node = try XCTUnwrap(explanation.node)

        XCTAssertEqual(explanation.schemaVersion, FlowExplanation.currentSchemaVersion)
        XCTAssertEqual(explanation.base, RevisionIdentity("base"))
        XCTAssertEqual(explanation.target, RevisionIdentity("head"))
        XCTAssertEqual(explanation.noise, .showAll)
        XCTAssertEqual(node.kind, .condition)
        XCTAssertEqual(node.label, "if item.isTaxable")
        XCTAssertEqual(node.oldLabel, "if item.taxable")
        XCTAssertEqual(node.oldNodeID, ExplainFixture.graphID("old", "i"))
        XCTAssertEqual(node.newNodeID, ExplainFixture.graphID("new", "i"))
        XCTAssertEqual(node.newLine, 4)
        XCTAssertEqual(node.oldLine, 3)
        XCTAssertEqual(node.state, .modified)
        XCTAssertEqual(node.reportedState, .modified)
        XCTAssertEqual(node.confidence, MatchConfidence(tier: .gumTree, score: 0.75))
        XCTAssertNil(node.noise)

        let retained = try XCTUnwrap(explain("t").node)
        XCTAssertNil(retained.oldLabel, "An unchanged label is not repeated")
    }

    func testVisibilityShowsWhatEachNoisePolicyMakesOfTheNode() throws {
        let realChange = try XCTUnwrap(explain("i").node)
        XCTAssertEqual(realChange.visibility, FlowNoisePolicy.allCases.map {
            FlowExplainVisibility(policy: $0, state: .modified, hidden: false)
        })

        let expectations: [(FlowNoiseLevel, [Bool])] = [
            (.formatting, [false, true, true]),
            (.optionalSyntax, [false, false, true]),
            (.rewrite, [false, false, false])
        ]
        for (level, hidden) in expectations {
            let report = ExplainFixture.report([ExplainFixture.shippingTotal(conditionNoise: level)])
            let condition = try XCTUnwrap(explain("i", report: report).node)
            XCTAssertEqual(condition.noise, level)
            XCTAssertEqual(condition.visibility.map(\.policy), FlowNoisePolicy.allCases)
            XCTAssertEqual(condition.visibility.map(\.hidden), hidden, "\(level)")
            XCTAssertEqual(condition.visibility.map(\.state), hidden.map { $0 ? .retained : .modified }, "\(level)")

            // The statement the condition controls is affected only where the condition's change is shown.
            let statement = try XCTUnwrap(explain("x", report: report).node)
            XCTAssertEqual(statement.visibility.map(\.hidden), [false, false, false])
            XCTAssertEqual(statement.visibility.map(\.state), hidden.map { $0 ? .retained : .affected })
        }
    }

    func testThePolicyDecidesTheShownStateCausesAndCounts() throws {
        let report = ExplainFixture.report([ExplainFixture.shippingTotal(conditionNoise: .formatting)])
        let options = FlowExplainOptions(noise: .hideFormatting)
        let explanation = try explain("x", report: report, options: options)
        let node = try XCTUnwrap(explanation.node)

        XCTAssertEqual(explanation.noise, .hideFormatting)
        XCTAssertEqual(node.state, .retained)
        XCTAssertEqual(node.reportedState, .affected)
        XCTAssertEqual(node.causes, [], "A hidden trigger causes nothing")
        XCTAssertEqual(explanation.function.hiddenNodeCount, 1)
        XCTAssertEqual(explanation.function.counts.modified, 0)
        XCTAssertEqual(explanation.function.counts.affected, 2)

        let ret = try XCTUnwrap(explain("ret", report: report, options: options).node)
        XCTAssertEqual(ret.backwardSlice.changedNodes.map(\.id), [deltaID("g"), deltaID("p")])
    }

    func testSlicesCountTheirNodesAndListTheirChanges() throws {
        let node = try XCTUnwrap(explain("ret").node)

        XCTAssertEqual(node.forwardSlice, FlowExplainSlice(nodeCount: 2, changedNodes: []))
        XCTAssertEqual(node.backwardSlice.nodeCount, 9)
        XCTAssertEqual(node.backwardSlice.changedNodes.map(\.id), [deltaID("g"), deltaID("i"), deltaID("p")])
        XCTAssertEqual(
            node.backwardSlice.changedNodes.last,
            FlowExplainNodeReference(id: deltaID("p"), label: "print(fee)", state: .removed, oldLine: 8)
        )

        let condition = try XCTUnwrap(explain("i").node)
        XCTAssertEqual(condition.forwardSlice.changedNodes.map(\.id), [deltaID("p")])
        let upstream = condition.backwardSlice.changedNodes.map(\.id)
        XCTAssertFalse(upstream.contains(deltaID("i")), "The node itself is left out")
        XCTAssertEqual(
            condition.affectedNodes,
            [FlowExplainNodeReference(
                id: deltaID("x"),
                label: "total += item.tax",
                state: .affected,
                newLine: 5,
                oldLine: 4
            )]
        )
    }

    func testCoverageIsAbsentWithoutACoverageReport() throws {
        let node = try XCTUnwrap(explain("x").node)
        XCTAssertNil(node.coverage)
        XCTAssertNil(node.paths)
    }

    func testCoverageComesFromTheReportAndUntestedLinesFromItsRecords() throws {
        let report = ExplainFixture.report()
        // 0-based lines: guard 1, total 2, for 3, if 4, += 5, fee 8, return 9.
        let data = coverageData([(1, 1), (2, 1), (3, 1), (4, 1), (5, 0), (8, 1), (9, 1)])
        let coverage = FlowCoverageReport(report: report, coverage: data, options: FlowCoverageOptions(root: "/ci"))

        let reportOnly = FlowExplainOptions(coverage: coverage)
        XCTAssertEqual(
            try explain("x", options: reportOnly).node?.coverage,
            FlowExplainNodeCoverage(status: .uncovered, untestedLines: nil)
        )
        XCTAssertEqual(try explain("i", options: reportOnly).node?.coverage?.status, .covered)
        XCTAssertEqual(try explain("t", options: reportOnly).node?.coverage?.status, .unknown, "Unchanged")
        XCTAssertEqual(try explain("entry", options: reportOnly).node?.coverage?.status, .notApplicable)
        XCTAssertNil(try explain("p", options: reportOnly).node?.coverage, "A removed node has no target lines")

        let withRecords = FlowExplainOptions(coverage: coverage, coverageData: data)
        XCTAssertEqual(
            try explain("x", options: withRecords).node?.coverage,
            FlowExplainNodeCoverage(status: .uncovered, untestedLines: [5])
        )
        XCTAssertEqual(
            try explain("i", options: withRecords).node?.coverage,
            FlowExplainNodeCoverage(status: .covered, untestedLines: []),
            "A condition's lines are its header's, not its body's"
        )
        XCTAssertEqual(
            try explain("t", options: withRecords).node?.coverage,
            FlowExplainNodeCoverage(status: .covered, untestedLines: [])
        )
        XCTAssertEqual(
            try explain("entry", options: withRecords).node?.coverage,
            FlowExplainNodeCoverage(status: .notApplicable, untestedLines: nil)
        )
    }

    func testAStatementOverSeveralLinesListsItsUntestedLines() throws {
        // `let total = items.reduce(0) {` … `}` spans lines 2–4, and the tests never ran line 3.
        let function = ExplainFixture.function(nodes: [ExplainFixture.Node(
            name: "sum",
            state: .modified,
            label: "let total = items.reduce(0) { $0 + $1.price }",
            lines: 2 ... 4,
            endColumn: 5
        )])
        let report = ExplainFixture.report([function])
        let data = coverageData([(1, 1), (2, 0), (3, 1)])
        let coverage = FlowCoverageReport(report: report, coverage: data, options: FlowCoverageOptions(root: "/ci"))
        let options = FlowExplainOptions(coverage: coverage, coverageData: data)

        XCTAssertEqual(
            try explain("sum", report: report, options: options).node?.coverage,
            FlowExplainNodeCoverage(status: .partiallyCovered, untestedLines: [2])
        )
    }

    func testUnknownCoverageSaysWhyFromTheReportsDiagnostic() throws {
        let report = ExplainFixture.report()
        let unmatched = FlowExplainOptions(coverage: FlowCoverageReport(
            report: report,
            coverage: CoverageData(files: [])
        ))
        let noMatch = "No coverage file matches \(ExplainFixture.path), so its changes have unknown coverage."
        XCTAssertEqual(
            try explain("x", options: unmatched).node?.coverage,
            FlowExplainNodeCoverage(status: .unknown, reason: noMatch)
        )
        XCTAssertEqual(try explain("t", options: unmatched).node?.coverage?.reason, noMatch, "Unchanged")
        XCTAssertEqual(
            try explain("entry", options: unmatched).node?.coverage,
            FlowExplainNodeCoverage(status: .notApplicable)
        )
        let explanation = try explain("x", options: unmatched)
        XCTAssertTrue(
            FlowExplanationOutline.textLines(explanation).contains { $0.hasSuffix("Coverage: unknown. \(noMatch)") },
            FlowExplanationOutline.text(explanation)
        )

        // Coverage recorded at the base revision is stale for the target.
        let records = coverageData([(1, 1), (2, 1), (3, 1), (4, 1), (5, 0), (8, 1), (9, 1)])
        let atBase = CoverageData(files: records.files, revision: RevisionIdentity("base"))
        let stale = FlowCoverageReport(report: report, coverage: atBase, options: FlowCoverageOptions(root: "/ci"))
        let staleCoverage = try XCTUnwrap(
            explain("x", options: FlowExplainOptions(coverage: stale, coverageData: atBase)).node?.coverage
        )
        XCTAssertEqual(staleCoverage.status, .unknown)
        XCTAssertNil(staleCoverage.untestedLines, "Stale records are not read")
        XCTAssertEqual(staleCoverage.reason, stale.diagnostics.first?.message)
        XCTAssertEqual(
            staleCoverage.reason?.contains("was recorded at revision base, but the target is revision head."),
            true
        )

        // Coverage that matches gives no reason, even where it instruments none of a node's lines.
        let current = FlowCoverageReport(report: report, coverage: records, options: FlowCoverageOptions(root: "/ci"))
        let reportOnly = FlowExplainOptions(coverage: current)
        XCTAssertEqual(
            try explain("x", options: reportOnly).node?.coverage,
            FlowExplainNodeCoverage(status: .uncovered)
        )
        XCTAssertEqual(try explain("t", options: reportOnly).node?.coverage, FlowExplainNodeCoverage(status: .unknown))
        let sparse = coverageData([(5, 0)])
        let withRecords = FlowExplainOptions(
            coverage: FlowCoverageReport(report: report, coverage: sparse, options: FlowCoverageOptions(root: "/ci")),
            coverageData: sparse
        )
        XCTAssertEqual(
            try explain("i", options: withRecords).node?.coverage,
            FlowExplainNodeCoverage(status: .unknown, untestedLines: [])
        )
    }

    /// Coverage records for the fixture's file under `/ci`, as 0-based lines and their hit counts.
    private func coverageData(_ lines: [(Int, Int)]) -> CoverageData {
        CoverageData(files: [FileCoverage(
            path: "/ci/" + ExplainFixture.path,
            lines: lines.map { LineCoverage(line: $0.0, hits: $0.1) }
        )])
    }

    func testPathChangesThroughTheNode() throws {
        let report = ExplainFixture.report()
        let paths = FlowPathDeltaReport(report: report)
        let function = try XCTUnwrap(paths.functions.first { $0.id == StableID(rawValue: "shippingTotal.function") })
        let options = FlowExplainOptions(paths: paths)

        for name in ["ret", "r0", "i", "p"] {
            let node = try XCTUnwrap(explain(name, options: options).node?.paths)
            let expected = function.paths.compactMap { change in
                change.steps.first { $0.nodeID == deltaID(name) }.map {
                    FlowExplainPathChange(id: change.id, kind: change.kind, presence: $0.presence)
                }
            }
            XCTAssertFalse(expected.isEmpty, name)
            XCTAssertEqual(node, FlowExplainPaths(changes: expected, truncated: false), name)
        }
        let removed = try XCTUnwrap(explain("p", options: options).node?.paths)
        XCTAssertEqual(Set(removed.changes.map(\.presence)), [.old])
    }

    func testAnOverlayForADifferentFunctionLeavesTheNodesPathsEmpty() throws {
        let report = ExplainFixture.report()
        let paths = FlowPathDeltaReport(report: report)
        let otherFunctions = paths.functions.filter { $0.id != ExplainFixture.shippingTotal.id }
        let otherPaths = FlowPathDeltaReport(base: report.base, target: report.target, functions: otherFunctions)

        let explanation = try explain("x", options: FlowExplainOptions(paths: otherPaths))

        XCTAssertEqual(explanation.node?.paths, FlowExplainPaths(changes: [], truncated: false))
    }

    func testLegacyOverloadOverlaysUseTheRecordContainingTheNode() throws {
        let report = ExplainFixture.report()
        let function = ExplainFixture.shippingTotal
        let sourcePaths = FlowPathDelta(function: function)
        let queried = deltaID("x")
        let path = try XCTUnwrap(sourcePaths.paths.first { $0.steps.contains { $0.nodeID == queried } })
        let otherPath = try XCTUnwrap(sourcePaths.paths.first { !$0.steps.contains { $0.nodeID == queried } })
        let records = [otherPath, path].map {
            FlowPathDelta(
                id: function.id,
                displayName: function.displayName,
                path: function.path,
                paths: [$0],
                pathCounts: sourcePaths.pathCounts
            )
        }
        let pathReport = FlowPathDeltaReport(base: report.base, target: report.target, functions: records)
        let covered = NodeCoverage(id: queried, state: .affected, status: .covered, label: "mutate", line: 5)
        let other = NodeCoverage(id: deltaID("r0"), state: .added, status: .uncovered, label: "return", line: 1)
        let coverage = FlowCoverageReport(base: report.base, target: report.target, functions: [other, covered].map {
            FunctionCoverage(id: function.id, name: function.displayName, path: function.path, nodes: [$0])
        })
        let options = FlowExplainOptions(coverage: coverage, paths: pathReport)

        let node = try XCTUnwrap(explain("x", report: report, options: options).node)
        XCTAssertEqual(node.coverage?.status, .covered)
        XCTAssertEqual(node.paths?.changes.map(\.id), [path.id])
    }

    func testConcernAndWalkthroughStepsPlaceTheNode() throws {
        let concern = FlowConcern(
            id: StableID(rawValue: "concern"),
            kind: .behavioral,
            title: "Shipping total",
            memberIDs: [StableID(rawValue: "shippingTotal.entity")],
            links: []
        )
        let report = ExplainFixture.report(concerns: [concern])

        let explanation = try explain("x", report: report)
        XCTAssertEqual(
            explanation.function.concern,
            FlowExplainConcern(id: concern.id, kind: .behavioral, title: "Shipping total")
        )
        let steps = FlowWalkthrough.steps(for: report, policy: .showAll)
        let conditionStep = try XCTUnwrap(steps.first { $0.nodeIDs == [deltaID("i")] })
        XCTAssertEqual(explanation.node?.steps, [
            FlowExplainStep(id: conditionStep.id, narration: conditionStep.narration, role: .affected)
        ])
        XCTAssertEqual(try explain("i", report: report).node?.steps.map(\.role), [.highlighted])
        XCTAssertEqual(try explain("i", report: report).node?.steps.map(\.id), [conditionStep.id])

        let guardStep = try XCTUnwrap(steps.first { $0.nodeIDs.contains(deltaID("g")) })
        XCTAssertEqual(try explain("ret", report: report).node?.steps.map(\.id), [guardStep.id])
        XCTAssertEqual(try explain("t", report: report).node?.steps, [])
        let explainer = FlowExplainer(report: ExplainFixture.report())
        XCTAssertNil(try explainer.explain(.node(id: deltaID("x"))).function.concern)
    }

    func testFunctionSummarizesItsChangeCountsAndTriggers() throws {
        let explainer = FlowExplainer(report: ExplainFixture.report())
        let function = try explainer.explain(.function(name: "shippingTotal")).function

        XCTAssertEqual(function.id, StableID(rawValue: "shippingTotal.function"))
        XCTAssertEqual(function.path, ExplainFixture.path)
        XCTAssertEqual(function.change, FlowExplainEntityChange(
            kind: .modified,
            entityKind: .method,
            confidence: MatchConfidence(tier: .exactName, score: 1),
            oldName: "Cart.shippingTotal(items: [Item])",
            newName: "Cart.shippingTotal(items: [Item])",
            oldPath: ExplainFixture.path,
            newPath: ExplainFixture.path,
            oldLine: 0,
            newLine: 0
        ))
        XCTAssertEqual(
            function.counts,
            FlowExplainStateCounts(added: 2, removed: 1, modified: 1, affected: 3, retained: 4)
        )
        XCTAssertEqual(function.hiddenNodeCount, 0)
        XCTAssertEqual(function.triggerCount, 4)
        XCTAssertEqual(function.triggers.map(\.nodeID), ["g", "i", "x", "fee"].map(deltaID))
        XCTAssertEqual(function.triggers.first, FlowExplainTrigger(
            nodeID: deltaID("g"),
            label: "guard !items.isEmpty",
            state: .added,
            newLine: 1,
            oldLine: nil,
            affectedCount: 1,
            bases: [.control]
        ))

        let top = try FlowExplainer(report: ExplainFixture.report(), options: FlowExplainOptions(maximumTriggers: 2))
            .explain(.function(name: "shippingTotal")).function
        XCTAssertEqual(top.triggers.map(\.nodeID), [deltaID("g"), deltaID("i")])
        XCTAssertEqual(top.triggerCount, 4)
    }

    func testTriggersAffectingMoreNodesComeFirst() throws {
        let function = ExplainFixture.function(nodes: [
            ExplainFixture.Node(name: "c", state: .modified, kind: .condition, lines: 2 ... 2),
            ExplainFixture.Node(name: "s", state: .modified, lines: 3 ... 3),
            ExplainFixture.Node(name: "a", state: .affected, lines: 4 ... 4, causes: [ExplainFixture.data("s", "v")]),
            ExplainFixture.Node(name: "b", state: .affected, lines: 5 ... 5, causes: [
                ExplainFixture.data("s", "v"), ExplainFixture.control("c")
            ])
        ], edges: [
            ExplainFixture.edge("entry", "c"), ExplainFixture.edge("c", "s"), ExplainFixture.edge("s", "a"),
            ExplainFixture.edge("a", "b"), ExplainFixture.edge("b", "exit")
        ], classifications: [.conditionChanged])
        let explained = try FlowExplainer(report: ExplainFixture.report([function]))
            .explain(.function(name: "shippingTotal")).function

        XCTAssertEqual(explained.classifications, [.conditionChanged])
        XCTAssertEqual(explained.triggers.map(\.nodeID), [deltaID("s"), deltaID("c")])
        XCTAssertEqual(explained.triggers.map(\.affectedCount), [2, 1])
        XCTAssertEqual(explained.triggers.map(\.bases), [[.data], [.control]])
    }

    func testExplanationRoundTripsThroughJSON() throws {
        let report = ExplainFixture.report()
        let options = FlowExplainOptions(
            coverage: FlowCoverageReport(report: report, coverage: CoverageData(files: [])),
            paths: FlowPathDeltaReport(report: report)
        )
        let explanation = try explain("ret", report: report, options: options)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(explanation)

        XCTAssertEqual(try JSONDecoder().decode(FlowExplanation.self, from: data), explanation)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(json.hasPrefix("{\"base\":{\"value\":\"base\"},"), json)
        XCTAssertTrue(json.contains(#""query":{"node":{"id":"shippingTotal.d.ret"}},"schemaVersion":1,"#), json)
        XCTAssertFalse(json.contains("\"end\":null"), "Absent fields are not encoded")
    }

    func testExplanationsAreDeterministic() throws {
        let report = ExplainFixture.report()
        let options = FlowExplainOptions(paths: FlowPathDeltaReport(report: report))
        let first = try explain("ret", report: report, options: options)
        for _ in 0 ..< 5 {
            XCTAssertEqual(try explain("ret", report: report, options: options), first)
        }
    }
}
