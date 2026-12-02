@testable import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaParse
import Foundation
import Synchronization
import XCTest

final class ConcernTypeScopeTests: XCTestCase {
    private let swiftExtension = """
    struct Box<Item> {}
    extension Box { func render(_ item: Item) -> Int { return 1 } }
    """

    func testSwiftAndGoGenericScopesKeepExternalReferencesAndExcludeShadowedNames() throws {
        let fixtures: [(String, SourceLanguage, String)] = [
            ("scope.swift", .swift, """
            struct Item { var cost: Int }
            struct Config { var value: Int }
            struct Renderer<Item> {
                func render(_ item: Item) -> Int {
                    let copy: Item = item
                    let config: Config = load()
                    use(copy, config)
                    return 1
                }
            }
            """),
            ("scope.go", .go, """
            package p
            type Item struct { cost int }
            type Config struct { value int }
            func render[Item, Other any](item Item, other Other) int {
                var copy Item = item
                var config Config
                use(copy, config, other)
                return 1
            }
            """),
            ("receiver.go", .go, """
            package p
            type Item struct { cost int }
            type Config struct { value int }
            type Box[Element any] struct { value Element }
            func (box *Box[Item]) render() int {
                var copy Item = box.value
                var config Config
                use(copy, config)
                return 1
            }
            """),
            ("function.swift", .swift, """
            struct Item { var cost: Int }
            struct Config { var value: Int }
            func render<Item>(_ item: Item) -> Int {
                let copy: Item = item
                let config: Config = load()
                use(copy, config)
                return 1
            }
            """)
        ]
        for (path, language, before) in fixtures {
            let after = before.replacingOccurrences(
                of: language == .swift ? ": Int }" : " int }",
                with: language == .swift ? ": Int64 }" : " int64 }"
            )
            .replacingOccurrences(of: "return 1", with: "return 2")
            let report = try analyze([comparison(path, language, before, after)])
            try assertReference(to: "Config", excluding: "Item", in: report, message: path)
            XCTAssertEqual(HeuristicConcernGrouper().concerns(for: report), report.concerns, path)
        }
    }

    func testGoAliasDeclarationOnlyReferencesTheRightHandType() throws {
        let before = """
        package p
        type Local struct { cost int }
        type Config struct { value int }
        func render() int {
            type Local = Config
            return 1
        }
        """
        let after = before.replacingOccurrences(of: " int }", with: " int64 }")
            .replacingOccurrences(of: "return 1", with: "return 2")
        let report = try analyze([comparison("alias.go", .go, before, after)])
        try assertReference(to: "Config", excluding: "Local", in: report)
    }

    func testSavedScopesKeepRealTypeLinksAboveTheDefaultParseLimit() throws {
        let before = """
        const LIMIT = 1;
        interface Item { amount: number }
        interface Config { value: number }
        function render<Item>(item: Item) {
            const copy = item as Item;
            let config: Config;
            return LIMIT + 1;
        }
        """ + "\n" + String(repeating: "0;\n", count: 34000)
        let after = before.replacingOccurrences(of: "LIMIT = 1", with: "LIMIT = 2")
            .replacingOccurrences(of: "number }", with: "string }")
            .replacingOccurrences(of: "LIMIT + 1", with: "LIMIT + 2")
        let report = try analyze([comparison("scope.ts", .typescript, before, after)], limits: AnalysisLimits(
            maximumSyntaxNodesPerFile: 130_000
        ))
        let render = try entityID("render", in: report)
        let config = try entityID("Config", in: report)
        let limit = try entityID("LIMIT", in: report)
        let item = try entityID("Item", in: report)
        let expected = try XCTUnwrap(report.concerns)
        XCTAssertTrue(expected.contains { $0.memberIDs == [item] })
        XCTAssertEqual(Set(expected.flatMap(\.links)), [
            FlowConcernLink(from: render, to: config, reason: .reference),
            FlowConcernLink(from: render, to: limit, reason: .reference)
        ])
        let saved = try JSONEncoder().encode(report)
        XCTAssertTrue(try XCTUnwrap(String(bytes: saved, encoding: .utf8)).contains("\"concernTypeScopes\""))
        let decoded = try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: saved)
        XCTAssertEqual(HeuristicConcernGrouper().concerns(for: decoded), expected)

        let oldJSON = try JSONEncoder().encode(legacy(report))
        XCTAssertFalse(try XCTUnwrap(String(bytes: oldJSON, encoding: .utf8)).contains("\"concernTypeScopes\""))
        let old = try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: oldJSON)
        let regrouped = HeuristicConcernGrouper().concerns(for: old)
        XCTAssertEqual(regrouped.flatMap(\.links), [FlowConcernLink(from: render, to: limit, reason: .reference)])
    }

    func testRegroupingReusesLegacyFileFactsAndSkipsRecoveryForSavedScopes() throws {
        let before = "interface Config { amount: number }\nfunction render() { let item: Config; return 1; }"
        let after = before.replacingOccurrences(of: "amount: number", with: "amount: string")
            .replacingOccurrences(of: "return 1", with: "return 2")
        let unchanged = "function normalize(value: number) { return value; }"
        let changed = (0 ..< 17).map { "scope\($0).ts" }
        let comparisons = changed.map { comparison($0, .typescript, before, after + "\n// caf\u{e9}\n") }
        let skipped = comparison("unchanged.ts", .typescript, unchanged, unchanged)
        let report = try analyze(comparisons + [skipped])
        let seen = Mutex<[String]>([])
        let grouper = HeuristicConcernGrouper(parseTarget: { snapshot in
            seen.withLock { $0.append(snapshot.path) }
            return try SourceSyntaxParser().parse(snapshot)
        })
        XCTAssertEqual(grouper.concerns(for: report), report.concerns)
        XCTAssertEqual(
            grouper.concerns(for: FlowNoiseFilter.apply(.hideCosmetic, to: report).with(concerns: nil)),
            report.concerns
        )
        XCTAssertEqual(seen.withLock { $0 }, [])

        let old = legacy(report)
        XCTAssertEqual(grouper.concerns(for: old), report.concerns)
        XCTAssertEqual(grouper.concerns(for: old), report.concerns)
        XCTAssertEqual(seen.withLock { $0.sorted() }, changed.sorted())

        let revision = comparison(changed[0], .typescript, before, after + "\n// cafe\u{301}\n")
        let updated = try analyze([revision] + Array(comparisons.dropFirst()) + [skipped])
        XCTAssertEqual(grouper.concerns(for: legacy(updated)), updated.concerns)
        XCTAssertEqual(grouper.concerns(for: old), report.concerns)
        XCTAssertEqual(grouper.concerns(for: legacy(updated)), updated.concerns)
        XCTAssertEqual(seen.withLock { $0.sorted() }, (changed + [changed[0]]).sorted())

        let nextRevision = RevisionIdentity("next")
        let advanced = comparisons.compactMap { file -> FileComparison? in
            guard let snapshot = file.new else { return nil }
            return FileComparison(old: file.old, new: SourceSnapshot(
                path: snapshot.path, revision: nextRevision, language: snapshot.language, text: snapshot.text
            ))
        }
        let next = try analyze(advanced)
        XCTAssertEqual(grouper.concerns(for: legacy(next)), next.concerns)
        XCTAssertEqual(seen.withLock { $0.sorted() }, (changed + [changed[0]]).sorted())
    }

    func testRegroupingUsesEnrichedCallGraphWithSavedScopes() throws {
        let before = """
        interface Config { value: number }
        function render() { let config: Config; return 1; }
        function audit() { return 3; }
        """
        let after = before.replacingOccurrences(of: "value: number", with: "value: string")
            .replacingOccurrences(of: "return 1", with: "return 2")
            .replacingOccurrences(of: "return 3", with: "return 4")
        let report = try analyze([comparison("scope.ts", .typescript, before, after)])
        let render = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "render" })
        let audit = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "audit" })
        let enricher = AddCall(caller: CallGraphNode.stableID(for: render), callee: CallGraphNode.stableID(for: audit))
        let enriched = try report.enrichingCallGraph(using: enricher, sourceFiles: [])
        let grouper = HeuristicConcernGrouper(parseTarget: { _ in
            XCTFail("Enriched reports should keep their scopes")
            throw SourceSyntaxParserError.parserInitialization
        })
        let concerns = grouper.concerns(for: enriched)
        XCTAssertEqual(concerns.count, 1)
        XCTAssertEqual(Set(concerns.flatMap(\.links).map(\.reason)), [.call, .reference])
    }

    func testGenericExpressionReferencesRespectSwiftAndGoBindings() throws {
        for expression in ["Item()", "Item.self"] {
            let before = """
            protocol Constructible { init() }
            struct Item { var cost: Int }
            struct Config { var value: Int }
            func render<Item: Constructible>(_ item: Item) -> Int {
                _ = \(expression)
                let config: Config = load()
                return 1
            }
            """
            let after = before.replacingOccurrences(of: ": Int }", with: ": Int64 }")
                .replacingOccurrences(of: "return 1", with: "return 2")
            let report = try analyze([comparison("scope.swift", .swift, before, after)])
            try assertReference(to: "Config", excluding: "Item", in: report, message: expression)
        }
        let before = """
        package p
        type Item struct { cost int }
        type Config struct { value int }
        func render[Item ~int](v int) int {
            _ = Item(v)
            var config Config
            return 1
        }
        """
        let after = before.replacingOccurrences(of: " int }", with: " int64 }")
            .replacingOccurrences(of: "return 1", with: "return 2")
        let report = try analyze([comparison("scope.go", .go, before, after)])
        try assertReference(to: "Config", excluding: "Item", in: report)
    }

    func testTypeScriptGenericKeepsTheSameSpelledValueReference() throws {
        let before = "const Item = 1;\nfunction render<Item>(item: Item) { return Item + 1; }"
        let after = "const Item = 2;\nfunction render<Item>(item: Item) { return Item + 2; }"
        let report = try analyze([comparison("scope.ts", .typescript, before, after)])
        let link = try FlowConcernLink(
            from: entityID("render", in: report), to: entityID("Item", in: report), reason: .reference
        )
        XCTAssertEqual(report.concerns?.flatMap(\.links), [link])
    }

    func testLegacyFactCacheEvictsTheLeastRecentlyUsedFile() throws {
        let inputs = try ["one.ts", "two.ts", "three.ts"].map { path in
            let report = try analyze([comparison(path, .typescript, "let value = 1", "let value = 2")])
            return TypeScopeInputs(files: report.files)
        }
        let seen = Mutex<[String]>([])
        let cache = TypeScopeCache(maximumEntries: 2) { snapshot in
            seen.withLock { $0.append(snapshot.path) }
            return try SourceSyntaxParser().parse(snapshot)
        }
        for index in [0, 1, 0, 2, 0, 1] {
            _ = try cache.resolve(inputs[index])
        }
        XCTAssertEqual(seen.withLock { $0 }, ["one.ts", "two.ts", "three.ts", "two.ts"])

        let tooSmall = TypeScopeCache(maximumCost: 1) { snapshot in
            seen.withLock { $0.append(snapshot.path) }
            return try SourceSyntaxParser().parse(snapshot)
        }
        XCTAssertEqual(try tooSmall.resolve(inputs[0]), try tooSmall.resolve(inputs[0]))
        XCTAssertEqual(seen.withLock { Array($0.suffix(2)) }, ["one.ts", "one.ts"])
    }

    func testOverCapacityRegroupUsesTheHitsItStartedWith() throws {
        let comparisons = (0 ..< 3).map { index in
            comparison("scope\(index).ts", .typescript, "let value\(index) = 1", "let value\(index) = 2")
        }
        let report = try analyze(comparisons)
        let inputs = TypeScopeInputs(files: report.files)
        XCTAssertEqual(inputs.requests.count, 3)
        let parses = Mutex(0)
        let cache = TypeScopeCache(maximumEntries: 2) { snapshot in
            parses.withLock { $0 += 1 }
            return try SourceSyntaxParser().parse(snapshot)
        }
        let expected = try cache.resolve(inputs)
        XCTAssertEqual(parses.withLock { $0 }, 3)
        XCTAssertEqual(try cache.resolve(inputs), expected)
        XCTAssertEqual(parses.withLock { $0 }, 4)
        XCTAssertEqual(try cache.resolve(inputs), expected)
        XCTAssertEqual(parses.withLock { $0 }, 5)
    }

    func testLegacyRegroupRetriesTransientParserFailure() throws {
        let before = "interface Config { value: number }\nfunction render() { let config: Config; return 1; }"
        let after = before.replacingOccurrences(of: ": number", with: ": string")
            .replacingOccurrences(of: "return 1", with: "return 2")
        let report = try analyze([comparison("scope.ts", .typescript, before, after)])
        let parses = Mutex(0)
        let grouper = HeuristicConcernGrouper(parseTarget: { snapshot in
            let attempt = parses.withLock {
                $0 += 1
                return $0
            }
            if attempt == 1 {
                throw SourceSyntaxParserError.parserInitialization
            }
            return try SourceSyntaxParser().parse(snapshot)
        })
        let previous = legacy(report)
        XCTAssertNotEqual(grouper.concerns(for: previous), report.concerns)
        XCTAssertEqual(grouper.concerns(for: previous), report.concerns)
        XCTAssertEqual(grouper.concerns(for: previous), report.concerns)
        XCTAssertEqual(parses.withLock { $0 }, 2)
    }

    func testLegacyRegroupCachesDeterministicLanguageMismatch() throws {
        let report = try analyze([comparison("scope.ts", .typescript, "let value = 1", "let value = 2")])
        let parses = Mutex(0)
        let grouper = HeuristicConcernGrouper(parseTarget: { snapshot in
            parses.withLock { $0 += 1 }
            return try SwiftSyntaxParser().parse(snapshot)
        })
        let previous = legacy(report)
        let first = grouper.concerns(for: previous)
        XCTAssertEqual(grouper.concerns(for: previous), first)
        XCTAssertEqual(parses.withLock { $0 }, 1)
    }

    func testLegacyRegroupCachesRejectedBundledGrammar() throws {
        let report = try analyze([comparison("scope.ts", .typescript, "let value = 1", "let value = 2")])
        let parses = Mutex(0)
        let grouper = HeuristicConcernGrouper(parseTarget: { _ in
            parses.withLock { $0 += 1 }
            throw BundledGrammarSetupError.rejected(grammar: "typescript", detail: "languageFailure")
        })
        let previous = legacy(report)
        let first = grouper.concerns(for: previous)
        XCTAssertEqual(grouper.concerns(for: previous), first)
        XCTAssertEqual(parses.withLock { $0 }, 1)
    }

    func testLegacyRecoveryReportsOneSummaryPerRegroupForManyFiles() throws {
        let after = swiftExtension.replacingOccurrences(of: "return 1", with: "return 2")
        let fileCount = 257
        var files: [FileFlowDelta] = []
        var stored: ConcernTypeScopes = [:]
        for index in 0 ..< fileCount {
            let path = "scope\(index).swift"
            let report = try analyze([comparison(path, .swift, swiftExtension, after)])
            files.append(contentsOf: report.files)
            stored[path] = try XCTUnwrap(report.concernTypeScopes?[path])
        }
        let inputs = TypeScopeInputs(files: files, swiftExtensionsOnly: true)
        let declarationCount = stored.values.reduce(0) { $0 + $1.count }
        XCTAssertEqual(stored.count, fileCount)
        let diagnostics = Mutex<[TypeScopeCache.FallbackDiagnostic]>([])
        let cache = TypeScopeCache(
            reportFallback: { diagnostic in diagnostics.withLock { $0.append(diagnostic) } },
            parse: { _ in throw SourceSyntaxParserError.nodeLimitExceeded(limit: 2) }
        )

        for _ in 0 ..< 2 {
            XCTAssertEqual(try cache.resolve(inputs, retaining: stored), stored)
            let messages = diagnostics.withLock { messages in
                defer { messages.removeAll() }
                return messages
            }
            XCTAssertEqual(messages.count, fileCount + 1)
            XCTAssertEqual(messages.last, .summary(files: fileCount, declarations: declarationCount))
            let files = messages.compactMap { diagnostic -> String? in
                guard case let .file(path, _) = diagnostic else { return nil }
                return path
            }
            XCTAssertEqual(Set(files), Set(stored.keys))
        }
    }

    func testLegacyRecoveryReportsFallbacksForDifferentBodiesInSameSource() throws {
        let path = "scope.swift"
        let after = """
        struct Box<Item> {}
        extension Box {
            func first(_ item: Item) -> Int { return 2 }
            func second(_ item: Item) -> Int { return 3 }
        }
        """
        let reports = try [2, 3].map { value in
            let before = after.replacingOccurrences(of: "return \(value)", with: "return 1")
            return try analyze([comparison(path, .swift, before, after)])
        }
        let inputs = reports.map { TypeScopeInputs(files: $0.files, swiftExtensionsOnly: true) }
        XCTAssertNotEqual(inputs[0].requests[path]?.bodies, inputs[1].requests[path]?.bodies)
        let diagnostics = Mutex<[TypeScopeCache.FallbackDiagnostic]>([])
        let cache = TypeScopeCache(
            reportFallback: { diagnostic in diagnostics.withLock { $0.append(diagnostic) } },
            parse: { _ in throw SourceSyntaxParserError.nodeLimitExceeded(limit: 2) }
        )

        var expected: [TypeScopeCache.FallbackDiagnostic] = []
        for (report, request) in zip(reports, inputs) {
            let stored = try XCTUnwrap(report.concernTypeScopes)
            let count = try XCTUnwrap(stored[path]?.count)
            XCTAssertEqual(try cache.resolve(request, retaining: stored), stored)
            expected += [.file(path: path, declarations: count), .summary(files: 1, declarations: count)]
        }
        XCTAssertEqual(diagnostics.withLock { $0 }, expected)
    }

    func testFallbackMessagesPluralizeScopesAndFilesIndependently() {
        typealias Diagnostic = TypeScopeCache.FallbackDiagnostic
        XCTAssertEqual(
            Diagnostic.file(path: "/tmp/Use.swift", declarations: 1).message,
            "Kept 1 saved type scope in Use.swift after legacy recovery could not verify it"
        )
        XCTAssertEqual(
            Diagnostic.summary(files: 1, declarations: 1).message,
            "Kept 1 saved type scope across 1 file after legacy recovery could not verify it"
        )
        XCTAssertEqual(
            Diagnostic.summary(files: 1, declarations: 2).message,
            "Kept 2 saved type scopes across 1 file after legacy recovery could not verify them"
        )
        XCTAssertEqual(
            Diagnostic.summary(files: 2, declarations: 3).message,
            "Kept 3 saved type scopes across 2 files after legacy recovery could not verify them"
        )
    }

    func testCancelledLegacyRecoveryPreservesScopesAndReportsTheNextFailure() throws {
        let cancelledPath = "Cancelled.swift"
        let otherPath = "Other.swift"
        let after = swiftExtension.replacingOccurrences(of: "return 1", with: "return 2")
        let report = try analyze([cancelledPath, otherPath].map { comparison($0, .swift, swiftExtension, after) })
        let inputs = TypeScopeInputs(files: report.files, swiftExtensionsOnly: true)
        let stored = try XCTUnwrap(report.concernTypeScopes)
        var previous = stored
        previous[otherPath] = try XCTUnwrap(stored[otherPath]).mapValues { _ in ["Stale"] }
        let attempts = Mutex(0)
        let diagnostics = Mutex<[TypeScopeCache.FallbackDiagnostic]>([])
        let cache = TypeScopeCache(
            reportFallback: { diagnostic in diagnostics.withLock { $0.append(diagnostic) } },
            parse: { snapshot in
                guard snapshot.path == cancelledPath else { return try SourceSyntaxParser().parse(snapshot) }
                let attempt = attempts.withLock {
                    $0 += 1
                    return $0
                }
                if attempt == 1 {
                    throw CancellationError()
                }
                throw SourceSyntaxParserError.nodeLimitExceeded(limit: 2)
            }
        )

        XCTAssertEqual(try cache.resolve(inputs, retaining: previous), stored)
        XCTAssertTrue(diagnostics.withLock { $0.isEmpty })
        XCTAssertEqual(try cache.resolve(inputs, retaining: previous), stored)
        let count = try XCTUnwrap(stored[cancelledPath]?.count)
        XCTAssertEqual(diagnostics.withLock { $0 }, [
            .file(path: cancelledPath, declarations: count), .summary(files: 1, declarations: count)
        ])
        XCTAssertEqual(attempts.withLock { $0 }, 2)
    }

    func testReportEqualityIncludesScopeProvenance() throws {
        let report = try analyze([comparison("types.ts", .typescript, "let value = 1", "let value = 2")])
        let older = RevisionFlowDeltaReport(
            base: report.base,
            target: report.target,
            files: report.files,
            callGraph: report.callGraph,
            diagnostics: report.diagnostics,
            concerns: report.concerns,
            concernTypeScopes: report.concernTypeScopes,
            concernScopeVersion: 1
        )
        let unversioned = legacy(report)
        let decoded = try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: JSONEncoder().encode(report))
        XCTAssertEqual(report.concernScopeVersion, RevisionFlowDeltaReport.currentConcernScopeVersion)
        XCTAssertEqual(older.concernScopeVersion, 1)
        XCTAssertNil(unversioned.concernScopeVersion)
        XCTAssertEqual(report, decoded)
        XCTAssertNotEqual(report, older)
        XCTAssertNotEqual(report, unversioned)
        XCTAssertNotEqual(older, unversioned)
        XCTAssertEqual(Set([report, decoded, older, unversioned]).count, 3)
        XCTAssertNotEqual(report, report.with(concerns: nil))
    }

    private struct AddCall: CallGraphEnriching {
        let caller: StableID
        let callee: StableID

        func enrich(_ graph: CallGraph, sourceFiles _: [String]) throws -> CallGraph {
            let edge = CallGraphEdge(caller: caller, callee: callee, state: .added)
            return CallGraph(nodes: graph.nodes, edges: graph.edges + [edge])
        }
    }

    private func entityID(_ name: String, in report: RevisionFlowDeltaReport) throws -> StableID {
        try XCTUnwrap(report.entityChanges.first { $0.new?.name == name }?.entityID)
    }

    private func legacy(_ report: RevisionFlowDeltaReport) -> RevisionFlowDeltaReport {
        RevisionFlowDeltaReport(
            base: report.base,
            target: report.target,
            files: report.files,
            callGraph: report.callGraph,
            diagnostics: report.diagnostics,
            concerns: report.concerns
        )
    }

    private func assertReference(
        to name: String, excluding shadowed: String, in report: RevisionFlowDeltaReport, message: String = ""
    ) throws {
        let target = try XCTUnwrap(report.entityChanges.first { $0.new?.name == name }?.entityID)
        let excluded = try XCTUnwrap(report.entityChanges.first { $0.new?.name == shadowed }?.entityID)
        let render = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "render" }?.entityID)
        let concerns = try XCTUnwrap(report.concerns)
        XCTAssertTrue(concerns.contains { $0.memberIDs == [excluded] }, message)
        let references = concerns.flatMap(\.links).filter { $0.reason == .reference }
        XCTAssertEqual(references, [FlowConcernLink(from: render, to: target, reason: .reference)], message)
    }

    private func comparison(
        _ path: String,
        _ language: SourceLanguage,
        _ before: String,
        _ after: String
    ) -> FileComparison {
        FileComparison(
            old: SourceSnapshot(path: path, revision: RevisionIdentity("base"), language: language, text: before),
            new: SourceSnapshot(path: path, revision: RevisionIdentity("target"), language: language, text: after)
        )
    }

    private func analyze(
        _ files: [FileComparison], limits: AnalysisLimits = .default
    ) throws -> RevisionFlowDeltaReport {
        try FlowDeltaAnalyzer().analyze(
            RevisionComparison(base: RevisionIdentity("base"), target: RevisionIdentity("target"), files: files),
            limits: limits
        )
    }
}

extension ConcernTypeScopeTests {
    func testCancellationDuringLegacyMergeDiscardsFallbackDiagnostics() async throws {
        let after = swiftExtension.replacingOccurrences(of: "return 1", with: "return 2")
        let files = ["First.swift", "Second.swift"].map { comparison($0, .swift, swiftExtension, after) }
        let report = try analyze(files)
        let inputs = TypeScopeInputs(files: report.files, swiftExtensionsOnly: true)
        let stored = try XCTUnwrap(report.concernTypeScopes)
        XCTAssertEqual(inputs.requests.count, 2)
        XCTAssertEqual(stored.count, 2)
        let diagnostics = Mutex<[TypeScopeCache.FallbackDiagnostic]>([])
        let cache = TypeScopeCache(
            reportFallback: { diagnostic in diagnostics.withLock { $0.append(diagnostic) } },
            parse: { _ in throw SourceSyntaxParserError.nodeLimitExceeded(limit: 2) }
        )

        // Cancel before the second file, then just after the final file.
        for checkpoint in [2, 3] {
            let cancelled = Task {
                var checks = 0
                return try cache.mergeRecovered([:], into: stored, for: inputs, cancelledPaths: []) {
                    checks += 1
                    if checks == checkpoint {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    try Task.checkCancellation()
                }
            }
            do {
                _ = try await cancelled.value
                XCTFail("Expected the merge to throw at checkpoint \(checkpoint)")
            } catch is CancellationError {}
            XCTAssertTrue(diagnostics.withLock { $0.isEmpty })
        }

        XCTAssertEqual(try cache.resolve(inputs, retaining: stored), stored)
        let emitted = diagnostics.withLock { $0 }
        XCTAssertEqual(emitted.count, 3)
        for (path, scopes) in stored {
            XCTAssertTrue(emitted.contains(.file(path: path, declarations: scopes.count)))
        }
        let declarations = stored.values.reduce(0) { $0 + $1.count }
        XCTAssertEqual(emitted.last, .summary(files: 2, declarations: declarations))
    }
}
