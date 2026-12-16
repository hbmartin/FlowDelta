import FlowDeltaCore
import XCTest

/// A coverage report gives every changed target-side node a status from the lines its source ranges span, and lists
/// the uncovered and partially covered ones as untested changes.
final class CoverageReportTests: XCTestCase {
    // swift6-safety-justification: each test calls the provider synchronously on one thread.
    private final class RecordingProvider: CoverageProviding, @unchecked Sendable {
        let data: CoverageData
        private(set) var requests: [[String]] = []

        init(_ data: CoverageData) {
            self.data = data
        }

        func coverage(for paths: [String]) throws -> CoverageData {
            requests.append(paths)
            return data
        }
    }

    private let calcText = """
    func total(_ values: [Int]) -> Int {
        var sum = 0
        for value in values {
            if value > 10 {
                sum += value * 2
            } else {
                sum += value
            }
        }
        log(sum,
            level: .debug)
        return sum
    }
    """

    private var calcCoverage: FileCoverage {
        FileCoverage(
            path: "/ci/repo/Sources/Calc.swift",
            lines: [(1, 1), (2, 3), (3, 2), (4, 0), (6, 2), (9, 1), (10, 0), (11, 1), (12, 0)].map {
                LineCoverage(line: $0.0, hits: $0.1)
            },
            branches: [
                BranchCoverage(line: 3, block: "0", branch: "0", taken: 0),
                BranchCoverage(line: 3, block: "0", branch: "1", taken: 2)
            ]
        )
    }

    private var report: RevisionFlowDeltaReport {
        RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            files: [
                file("Sources/Calc.swift", text: calcText, functions: [function("total", path: "Sources/Calc.swift", [
                    node("for value in values", .modified, lines: 2 ... 2),
                    node("if value > 10", .added, lines: 3 ... 3, kind: .condition),
                    node("sum += value * 2", .added, lines: 4 ... 4),
                    node("else", .modified, lines: 5 ... 5),
                    node("sum += value", .affected, lines: 6 ... 6),
                    node("after for", .added, lines: 8 ... 8, synthesis: true),
                    node("log(sum, level: .debug)", .modified, lines: 9 ... 10),
                    node("return sum", .modified, lines: 11 ... 12, endColumn: 0),
                    node("var sum = 0", .retained, lines: 1 ... 1),
                    node("print(sum)", .removed, lines: 9 ... 9),
                    node("trailing comment", .modified, lines: 11 ... 11, noise: .formatting)
                ])]),
                file("Sources/Other.swift", text: "func other() {\n    run()\n}\n", functions: [
                    function("other", path: "Sources/Other.swift", [node("run()", .added, lines: 1 ... 1)])
                ]),
                file("Sources/Stale.swift", text: "func stale() {\n    go()\n}", functions: [
                    function("stale", path: "Sources/Stale.swift", [node("go()", .added, lines: 1 ... 1)])
                ])
            ]
        )
    }

    private var coverage: CoverageData {
        CoverageData(files: [
            calcCoverage,
            FileCoverage(
                path: "Sources/Stale.swift",
                lines: [LineCoverage(line: 1, hits: 1), LineCoverage(line: 40, hits: 1)]
            ),
            FileCoverage(path: "/ci/repo/Tests/CalcTests.swift", lines: [LineCoverage(line: 0, hits: 1)])
        ])
    }

    func testChangedNodesTakeTheStatusOfTheirInstrumentedLines() throws {
        let coverageReport = FlowCoverageReport(report: report, coverage: coverage)
        let total = try XCTUnwrap(coverageReport.functions.first)
        XCTAssertEqual(total.name, "total")
        XCTAssertEqual(total.path, "Sources/Calc.swift")
        let statuses = Dictionary(uniqueKeysWithValues: total.nodes.map { ($0.label, $0.status) })
        XCTAssertEqual(statuses, [
            "for value in values": .covered,
            "if value > 10": .partiallyCovered,
            "sum += value * 2": .uncovered,
            "else": .unknown,
            "sum += value": .covered,
            "after for": .notApplicable,
            "log(sum, level: .debug)": .partiallyCovered,
            "return sum": .covered,
            "trailing comment": .covered
        ])
        XCTAssertEqual(total.nodes.map(\.line), [2, 3, 4, 5, 6, 8, 9, 11, 11])
        XCTAssertEqual(total.nodes.first { $0.label == "sum += value" }?.state, .affected)
        XCTAssertEqual(total.status(ofNode: StableID(rawValue: "delta-sum += value * 2")), .uncovered)
        XCTAssertNil(total.status(ofNode: StableID(rawValue: "delta-var sum = 0")))
    }

    func testUntestedChangesListUncoveredAndPartialNodesByPathLineAndID() {
        let coverageReport = FlowCoverageReport(report: report, coverage: coverage)
        let untested: [(String, Int, DeltaState, CoverageStatus)] = [
            ("if value > 10", 3, .added, .partiallyCovered),
            ("sum += value * 2", 4, .added, .uncovered),
            ("log(sum, level: .debug)", 9, .modified, .partiallyCovered)
        ]
        XCTAssertEqual(coverageReport.untestedChanges, untested.map { label, line, state, status in
            UntestedChange(
                functionID: StableID(rawValue: "function-total"),
                functionName: "total",
                path: "Sources/Calc.swift",
                node: NodeCoverage(
                    id: StableID(rawValue: "delta-\(label)"),
                    state: state,
                    status: status,
                    label: label,
                    line: line
                )
            )
        })
        XCTAssertEqual(coverageReport.untestedChanges.map(\.line), [3, 4, 9])
        XCTAssertEqual(coverageReport.changedNodeCount, 10)
        XCTAssertEqual(coverageReport.count(of: .unknown), 3)
        XCTAssertEqual(coverageReport.count(of: .notApplicable), 1)
    }

    func testDocumentsSortNodesAndUntestedChangesDeterministically() {
        func entry(_ id: String, _ line: Int?, _ status: CoverageStatus) -> NodeCoverage {
            NodeCoverage(id: StableID(rawValue: id), state: .added, status: status, label: id, line: line)
        }
        let coverageReport = FlowCoverageReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            functions: [
                FunctionCoverage(id: StableID(rawValue: "f2"), name: "b", path: "z.swift", nodes: [
                    entry("n1", 1, .uncovered)
                ]),
                FunctionCoverage(id: StableID(rawValue: "f1"), name: "a", path: "a.swift", nodes: [
                    entry("n9", 5, .uncovered),
                    entry("n3", nil, .notApplicable),
                    entry("n2", 5, .partiallyCovered),
                    entry("n0", 2, .covered)
                ])
            ]
        )
        XCTAssertEqual(coverageReport.functions.map(\.name), ["b", "a"])
        XCTAssertEqual(coverageReport.functions.last?.nodes.map(\.id.rawValue), ["n0", "n2", "n9", "n3"])
        XCTAssertEqual(
            coverageReport.untestedChanges.map { "\($0.path):\($0.line):\($0.node.id)" },
            ["a.swift:5:n2", "a.swift:5:n9", "z.swift:1:n1"]
        )
        XCTAssertEqual(coverageReport.noise, .showAll)
        XCTAssertEqual(coverageReport.changedNodeCount, 4)
    }

    func testUnmatchedAndStaleFilesAreUnknownWithDiagnostics() throws {
        let coverageReport = FlowCoverageReport(report: report, coverage: coverage)
        // A stale match is not a file coverage was found for.
        XCTAssertEqual(coverageReport.files, [
            CoveragePathMatch(path: "Sources/Calc.swift", coveragePaths: ["/ci/repo/Sources/Calc.swift"], kind: .suffix)
        ])
        XCTAssertEqual(coverageReport.diagnostics.map(\.code), [.unmatchedFile, .staleFile])
        XCTAssertEqual(coverageReport.diagnostics.map(\.path), ["Sources/Other.swift", "Sources/Stale.swift"])
        let stale = try XCTUnwrap(coverageReport.diagnostics.last)
        XCTAssertEqual(stale.coveragePaths, ["Sources/Stale.swift"])
        XCTAssertTrue(stale.message.contains("line 41"), stale.message)
        XCTAssertTrue(stale.message.contains("3 lines"), stale.message)
        XCTAssertEqual(coverageReport.functions.map(\.name), ["total", "other", "stale"])
        XCTAssertEqual(coverageReport.functions.dropFirst().flatMap(\.nodes).map(\.status), [.unknown, .unknown])
    }

    func testStaleCheckReadsTheOwningFilesTextWhateverPathTheEntityRecords() {
        // The entity records its path differently from the file comparison; the check still reads the file's text.
        let report = RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            files: [file("Sources/Stale.swift", text: "func stale() {\n    go()\n}", functions: [
                function("stale", path: "./Sources/Stale.swift", [node("go()", .added, lines: 1 ... 1)])
            ])]
        )
        let data = CoverageData(files: [
            FileCoverage(
                path: "Sources/Stale.swift",
                lines: [LineCoverage(line: 1, hits: 1), LineCoverage(line: 40, hits: 1)]
            )
        ])
        let coverageReport = FlowCoverageReport(report: report, coverage: data)
        XCTAssertEqual(coverageReport.diagnostics.map(\.code), [.staleFile])
        XCTAssertEqual(coverageReport.files, [])
        XCTAssertEqual(coverageReport.functions.first?.nodes.map(\.status), [.unknown])
    }

    func testSpellingsAcrossTracefilesMergeBeforeStatusesAreRead() throws {
        let data = try CoverageFormat.parse(detecting: "SF:./Sources/Calc.swift\nDA:5,0\nend_of_record\n")
            .merging(CoverageFormat.parse(detecting: "SF:/ci/repo/Sources/Calc.swift\nDA:5,2\nend_of_record\n"))
        let coverageReport = FlowCoverageReport(report: report, coverage: data, options: .init(root: "/ci/repo"))
        XCTAssertEqual(
            coverageReport.files.first?.coveragePaths,
            ["./Sources/Calc.swift", "/ci/repo/Sources/Calc.swift"]
        )
        XCTAssertFalse(coverageReport.diagnostics.contains { $0.path == "Sources/Calc.swift" })
        let total = try XCTUnwrap(coverageReport.functions.first)
        XCTAssertEqual(total.status(ofNode: StableID(rawValue: "delta-sum += value * 2")), .covered)
    }

    func testCoverageOnTheLastLineOfTheTargetIsNotStale() {
        let data = CoverageData(files: [
            FileCoverage(
                path: "Sources/Stale.swift",
                lines: [LineCoverage(line: 1, hits: 0), LineCoverage(line: 2, hits: 1)]
            )
        ])
        let coverageReport = FlowCoverageReport(report: report, coverage: data)
        XCTAssertFalse(coverageReport.diagnostics.contains { $0.code == .staleFile })
        XCTAssertEqual(coverageReport.functions.last?.nodes.map(\.status), [.uncovered])
    }

    func testRootOptionAndNoisePolicyApply() throws {
        let options = FlowCoverageOptions(root: "/ci/repo", noise: .hideCosmetic)
        let coverageReport = FlowCoverageReport(report: report, coverage: coverage, options: options)
        XCTAssertEqual(coverageReport.files.first?.kind, .root)
        XCTAssertEqual(coverageReport.noise, .hideCosmetic)
        let labels = try XCTUnwrap(coverageReport.functions.first).nodes.map(\.label)
        XCTAssertFalse(labels.contains("trailing comment"))
        XCTAssertEqual(coverageReport.changedNodeCount, 9)
    }

    func testProviderIsAskedForChangedTargetPaths() throws {
        let provider = RecordingProvider(coverage)
        let coverageReport = try FlowCoverageReport(report: report, provider: provider)
        XCTAssertEqual(provider.requests, [["Sources/Calc.swift", "Sources/Other.swift", "Sources/Stale.swift"]])
        XCTAssertEqual(coverageReport, FlowCoverageReport(report: report, coverage: coverage))
    }

    /// The paths coverage can speak for are the ones a provider is asked for: each has a changed target node, as
    /// the noise policy shows it, that is neither structural nor without a source range. A file that only adds an
    /// entry and an exit, a node without a source range or hidden formatting has none.
    func testCoverablePathsAreTheOnesAProviderIsAskedFor() throws {
        func added(_ node: FlowNode) -> FlowNodeDelta {
            FlowNodeDelta(id: StableID(rawValue: "delta-\(node.label)"), old: nil, new: node, state: .added)
        }
        let entry = FlowNode(
            id: StableID(rawValue: "new-entry"),
            kind: .entry,
            label: "entry",
            sourceRanges: [SourceRange(start: location(0, 0), end: location(0, 14))],
            sourceOrder: 0
        )
        let exit = FlowNode(id: StableID(rawValue: "new-exit"), kind: .exit, label: "exit", sourceOrder: 1)
        let unplaced = FlowNode(id: StableID(rawValue: "new-unplaced"), kind: .basicBlock, label: "x()", sourceOrder: 0)
        let empty = function("noop", path: "Sources/Empty.swift", [added(entry), added(exit)])
        let bare = function("unplaced", path: "Sources/Unplaced.swift", [added(unplaced)])
        let spacing = function("spacing", path: "Sources/Spacing.swift", [
            node("f( )", .modified, lines: 0 ... 0, noise: .formatting)
        ])
        let report = RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            files: report.files + [
                file("Sources/Empty.swift", text: "func noop() {}\n", functions: [empty]),
                file("Sources/Unplaced.swift", text: "x()\n", functions: [bare]),
                file("Sources/Spacing.swift", text: "f( )\n", functions: [spacing])
            ]
        )

        for noise in [FlowNoisePolicy.showAll, .hideFormatting] {
            let provider = RecordingProvider(CoverageData(files: []))
            _ = try FlowCoverageReport(report: report, provider: provider, options: FlowCoverageOptions(noise: noise))
            let coverable = FlowCoverageReport.coverablePaths(in: report, noise: noise)
            XCTAssertEqual(provider.requests, [coverable], noise.rawValue)
        }
        XCTAssertEqual(
            FlowCoverageReport.coverablePaths(in: report, noise: .hideFormatting),
            ["Sources/Calc.swift", "Sources/Other.swift", "Sources/Stale.swift"]
        )
        XCTAssertEqual(
            FlowCoverageReport.coverablePaths(in: report, noise: .showAll),
            ["Sources/Calc.swift", "Sources/Other.swift", "Sources/Spacing.swift", "Sources/Stale.swift"]
        )
    }

    func testFunctionsWithoutChangedTargetNodesAreOmitted() {
        let removed = function("gone", path: "Sources/Gone.swift", [node("x()", .removed, lines: 1 ... 1)])
        let unchanged = function("same", path: "Sources/Gone.swift", [node("y()", .retained, lines: 2 ... 2)])
        let report = RevisionFlowDeltaReport(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            files: [file("Sources/Gone.swift", text: "a\nb\nc", functions: [removed, unchanged])]
        )
        let provider = RecordingProvider(CoverageData(files: []))
        let coverageReport = try? FlowCoverageReport(report: report, provider: provider)
        XCTAssertEqual(provider.requests, [[]])
        XCTAssertEqual(coverageReport?.functions, [])
        XCTAssertEqual(coverageReport?.diagnostics, [])
        XCTAssertEqual(coverageReport?.changedNodeCount, 0)
    }

    func testReportRoundTripsThroughJSON() throws {
        let coverageReport = FlowCoverageReport(report: report, coverage: coverage)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(coverageReport)
        XCTAssertEqual(try JSONDecoder().decode(FlowCoverageReport.self, from: data), coverageReport)
        XCTAssertEqual(try encoder.encode(FlowCoverageReport(report: report, coverage: coverage)), data)
    }

    func testLineIndexReadsRangesBranchesAndPartialLines() {
        let index = CoverageLineIndex(FileCoverage(
            path: "a.go",
            lines: [
                LineCoverage(line: 0, hits: 1),
                LineCoverage(line: 1, hits: 4, isPartial: true),
                LineCoverage(line: 2, hits: 0)
            ],
            branches: [
                BranchCoverage(line: 2, block: "0", branch: "0", taken: 1),
                BranchCoverage(line: 3, block: "0", branch: "0", taken: 1),
                BranchCoverage(line: 4, block: "0", branch: "0", taken: nil)
            ]
        ))
        XCTAssertEqual(index.status(of: flowNode("a", lines: 0 ... 0)), .covered)
        XCTAssertEqual(index.status(of: flowNode("b", lines: 1 ... 1)), .partiallyCovered)
        XCTAssertEqual(index.status(of: flowNode("c", lines: 2 ... 2)), .partiallyCovered)
        XCTAssertEqual(index.status(of: flowNode("d", lines: 3 ... 3)), .covered)
        XCTAssertEqual(index.status(of: flowNode("e", lines: 4 ... 4)), .uncovered)
        XCTAssertEqual(index.status(of: flowNode("f", lines: 5 ... 9)), .unknown)
        XCTAssertEqual(index.status(of: flowNode("g", lines: 0 ... 1, endColumn: 0)), .covered)
        XCTAssertEqual(index.status(of: flowNode("h", lines: 3 ... 9)), .partiallyCovered)
        XCTAssertEqual(
            index.status(of: FlowNode(id: StableID(rawValue: "i"), kind: .basicBlock, label: "", sourceOrder: 0)),
            .notApplicable
        )
        XCTAssertEqual(
            index.status(of: FlowNode(id: StableID(rawValue: "j"), kind: .exit, label: "exit", sourceOrder: 0)),
            .notApplicable
        )
    }

    func testStatementsNestedInAConstructDoNotCountTowardIt() {
        let hits = [(3, 3), (4, 0), (5, 3), (6, 3), (7, 3), (9, 1), (10, 0)]
        let index = CoverageLineIndex(FileCoverage(
            path: "a.swift",
            lines: hits.map { LineCoverage(line: $0.0, hits: $0.1) }
        ))
        // An `if` whose range spans its branches, as the Swift builder records it.
        let construct = flowNode("if", lines: 3 ... 7, kind: .condition)
        let thenBranch = flowNode("then", lines: 4 ... 4)
        let elseBranch = flowNode("else", lines: 6 ... 6)
        let join = flowNode("join", lines: 3 ... 7, synthesis: true)
        let guardNode = FlowNode(
            id: StableID(rawValue: "guard"),
            kind: .condition,
            label: "guard",
            sourceRanges: [SourceRange(start: location(9, 4), end: location(10, 9))],
            sourceOrder: 9
        )
        let exit = FlowNode(
            id: StableID(rawValue: "return"),
            kind: .basicBlock,
            label: "return",
            sourceRanges: [SourceRange(start: location(9, 20), end: location(10, 5))],
            sourceOrder: 10
        )
        let nodes = [construct, thenBranch, elseBranch, join, guardNode, exit]
        XCTAssertEqual(index.status(of: construct), .partiallyCovered)
        XCTAssertEqual(index.status(of: construct, within: nodes), .covered)
        XCTAssertEqual(index.status(of: thenBranch, within: nodes), .uncovered)
        XCTAssertEqual(index.status(of: guardNode, within: nodes), .covered, "Its first line always counts")
        XCTAssertEqual(index.status(of: exit, within: nodes), .partiallyCovered)
    }

    func testStatusNamesAndUntestedness() {
        XCTAssertEqual(CoverageStatus.allCases.filter(\.isUntested), [.partiallyCovered, .uncovered])
        XCTAssertEqual(
            CoverageStatus.allCases.map(\.displayName),
            ["covered", "partially covered", "uncovered", "unknown", "not applicable"]
        )
    }

    // MARK: Fixtures

    private func location(_ line: Int, _ column: Int) -> SourceLocation {
        SourceLocation(
            utf8Offset: line * 100 + column,
            utf16Offset: line * 100 + column,
            line: line,
            utf16Column: column
        )
    }

    private func flowNode(
        _ label: String,
        lines: ClosedRange<Int>,
        endColumn: Int = 12,
        kind: FlowNodeKind = .basicBlock,
        synthesis: Bool = false
    ) -> FlowNode {
        FlowNode(
            id: StableID(rawValue: "new-\(label)"),
            kind: kind,
            label: label,
            sourceRanges: [SourceRange(
                start: location(lines.lowerBound, 4),
                end: location(lines.upperBound, endColumn)
            )],
            sourceOrder: lines.lowerBound,
            synthesis: synthesis ? FlowNodeSynthesis(role: "for-exit", ownerSyntaxID: StableID(rawValue: "for")) : nil
        )
    }

    private func node(
        _ label: String,
        _ state: DeltaState,
        lines: ClosedRange<Int>,
        endColumn: Int = 12,
        kind: FlowNodeKind = .basicBlock,
        synthesis: Bool = false,
        noise: FlowNoiseLevel? = nil
    ) -> FlowNodeDelta {
        let flow = flowNode(label, lines: lines, endColumn: endColumn, kind: kind, synthesis: synthesis)
        let id = StableID(rawValue: "delta-\(label)")
        let trigger = StableID(rawValue: "delta-if value > 10")
        return FlowNodeDelta(
            id: id,
            old: state == .added ? nil : flow,
            new: state == .removed ? nil : flow,
            state: state,
            causality: state == .affected
                ? [CausalityLink(triggerID: trigger, affectedID: id, basis: .control, explanation: "")]
                : [],
            noise: noise
        )
    }

    private func function(_ name: String, path: String, _ nodes: [FlowNodeDelta]) -> FunctionFlowDelta {
        let range = SourceRange(start: location(0, 0), end: location(0, 0))
        let entity = SourceEntity(
            id: StableID(rawValue: "entity-\(name)"),
            kind: .function,
            name: name,
            qualifiedName: name,
            path: path,
            range: range,
            body: SyntaxNode(id: StableID(rawValue: "body-\(name)"), kind: "body", range: range, text: "")
        )
        return FunctionFlowDelta(
            id: StableID(rawValue: "function-\(name)"),
            entityChange: EntityChange(kind: .modified, old: entity, new: entity, confidence: nil),
            editScript: nil,
            oldGraph: nil,
            newGraph: nil,
            nodes: nodes,
            edges: []
        )
    }

    private func file(_ path: String, text: String, functions: [FunctionFlowDelta]) -> FileFlowDelta {
        FileFlowDelta(
            comparison: FileComparison(
                old: SourceSnapshot(path: path, revision: RevisionIdentity("base"), language: .swift, text: text),
                new: SourceSnapshot(path: path, revision: RevisionIdentity("target"), language: .swift, text: text)
            ),
            entityChanges: [],
            functionDeltas: functions
        )
    }
}
