@testable import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaParse
import Foundation
import Synchronization
import XCTest

final class SwiftExtensionScopeTests: XCTestCase {
    private let base = RevisionIdentity("base")
    private let target = RevisionIdentity("target")
    private let type = "struct Item { var value: Int }"
    private let nominal = "struct Box<Item> {}"
    private let implementation = """
    extension Box {
        func render() -> Int {
            let item: Item? = nil
            _ = item
            return 1
        }
    }
    """

    func testSameFileAndNestedDeclarationsInheritScope() throws {
        let simple = try analyze([file("Scope.swift", type + "\n" + nominal + "\n" + implementation)])
        try assertItemReference(in: simple, expected: false)
        let nested = """
        struct Outer<Item> {}
        extension Outer { struct Cell {} }
        """
        let extended = implementation.replacingOccurrences(of: "extension Box", with: "extension Outer.Cell")
        let report = try analyze([file("Scope.swift", [type, nested, extended].joined(separator: "\n"))])
        try assertItemReference(in: report, expected: false)
    }

    func testSameFileLookupExcludesLocalAndPotentiallyAbsentDeclarations() throws {
        for declaration in [
            "func local() { struct Box<Item> {} }",
            "#if FEATURE\nstruct Box<Item> {}\n#endif",
            "#if FIRST\nstruct Box<Item> {}\n#else\nstruct Box {}\n#endif"
        ] {
            let report = try analyze([file("Scope.swift", [type, declaration, implementation].joined(separator: "\n"))])
            try assertItemReference(in: report, expected: true)
        }
    }

    func testSameFileLookupUsesCompilationBranches() throws {
        let fixtures: [(name: String, text: String, hasReference: Bool)] = [
            ("unconditional nominal", "\(nominal)\n#if DEBUG\n\(implementation)\n#endif", false),
            ("entire file", "#if os(macOS)\n\(nominal)\n\(implementation)\n#endif", false),
            ("nested arm", "#if DEBUG\n\(nominal)\n#if FEATURE\n\(implementation)\n#endif\n#endif", false),
            ("elseif arm", "#if FIRST\nstruct Box {}\n#elseif SECOND\n\(nominal)\n\(implementation)\n#endif", false),
            ("else arm", "#if FIRST\nstruct Box {}\n#else\n\(nominal)\n\(implementation)\n#endif", false),
            ("exclusive arms", "#if DEBUG\n\(nominal)\n#else\n\(implementation)\n#endif", true),
            (
                "overlapping arms",
                "#if FIRST\n\(nominal)\n\(implementation)\n#endif\n#if SECOND\nstruct Box {}\n#endif",
                true
            )
        ]
        for (name, text, hasReference) in fixtures {
            let report = try analyze([file("Scope.swift", type), file("Use.swift", text)])
            try assertReference(to: "Item", in: report, expected: hasReference, message: name)
        }
    }

    func testLegacyRecoveryRetainsCorrectConditionalScope() throws {
        let source = file("Use.swift", "\(nominal)\n#if DEBUG\n\(implementation)\n#endif")
        let targetSource = try XCTUnwrap(source.new)
        let context = try SwiftExtensionScopeContext(
            targetRevision: target,
            bindings: [SwiftExtensionBinding(
                extensionLocation: location(of: "Box", after: "extension ", in: targetSource),
                nominalDeclaration: location(of: "Box", after: "struct ", in: targetSource)
            )]
        )
        let report = try analyze([file("Types.swift", type), source], context: context)
        try assertItemReference(in: report, expected: false)
        let previous = try withStoredScopes(report, scopes: XCTUnwrap(report.concernTypeScopes))
        XCTAssertEqual(HeuristicConcernGrouper().concerns(for: previous), report.concerns)
    }

    func testExplicitBindingUsesSupplementalFileAndSurvivesJSONRoundTrip() throws {
        let use = implementation.replacingOccurrences(
            of: "_ = item",
            with: "let config: Config? = nil\n        _ = (item, config)"
        )
        let sources = [file("Types.swift", type + "\nstruct Config { var value: Int }"), file("Use.swift", use)]
        let location = SwiftExtensionBinding.Location(path: "Use.swift", utf8Offset: "extension ".utf8.count)
        let binding = SwiftExtensionBinding(
            extensionLocation: location,
            nominalDeclaration: .init(path: "Box.swift", utf8Offset: "struct ".utf8.count)
        )
        let context = SwiftExtensionScopeContext(
            targetRevision: target,
            bindings: [binding],
            supplementalSources: [snapshot("Box.swift", nominal)]
        )
        let report = try analyze(sources, context: context)
        XCTAssertEqual(report.files.map(\.path), ["Types.swift", "Use.swift"])
        let currentVersion = RevisionFlowDeltaReport.currentConcernScopeVersion
        XCTAssertEqual(currentVersion, 2)
        XCTAssertEqual(report.concernScopeVersion, currentVersion)
        try assertItemReference(in: report, expected: false)
        try assertReference(to: "Config", in: report, expected: true)

        let scopes = try XCTUnwrap(report.concernTypeScopes)
        let grouper = HeuristicConcernGrouper(parseTarget: { _ in
            XCTFail("Regrouping a report with versioned scopes should use the saved scopes")
            throw SourceSyntaxParserError.parserInitialization
        })
        for version in [1, currentVersion, currentVersion + 1] {
            let versioned = withStoredScopes(report, scopes: scopes, version: version)
            let restored = try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: JSONEncoder().encode(versioned))
            XCTAssertEqual(restored.concernTypeScopes, scopes)
            XCTAssertEqual(restored.concernScopeVersion, version)
            let regrouped = grouper.concerns(for: restored)
            XCTAssertEqual(regrouped, report.concerns)
            let result = restored.with(concerns: regrouped)
            try assertItemReference(in: result, expected: false)
            try assertReference(to: "Config", in: result, expected: true)
        }
    }

    func testReportEqualityDistinguishesScopesFromDifferentBindings() throws {
        let source = file("Use.swift", implementation)
        let declaration = snapshot("Box.swift", nominal)
        let context = try SwiftExtensionScopeContext(
            targetRevision: target,
            bindings: [SwiftExtensionBinding(
                extensionLocation: location(of: "Box", after: "extension ", in: XCTUnwrap(source.new)),
                nominalDeclaration: location(of: "Box", after: "struct ", in: declaration)
            )],
            supplementalSources: [declaration]
        )
        let sources = [file("Types.swift", type), source]
        let unbound = try analyze(sources).with(concerns: nil)
        let bound = try analyze(sources, context: context).with(concerns: nil)
        XCTAssertEqual(unbound.concernScopeVersion, bound.concernScopeVersion)
        XCTAssertNotEqual(unbound, bound)
        XCTAssertEqual(Set([unbound, bound]).count, 2)

        let grouper = HeuristicConcernGrouper()
        try assertItemReference(in: unbound.with(concerns: grouper.concerns(for: unbound)), expected: true)
        try assertItemReference(in: bound.with(concerns: grouper.concerns(for: bound)), expected: false)
        let decoded = try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: JSONEncoder().encode(bound))
        XCTAssertEqual(decoded, bound)
        XCTAssertEqual(Set([decoded, bound]).count, 1)

        let savedLegacy = try withStoredScopes(bound, scopes: XCTUnwrap(bound.concernTypeScopes))
        let constructedLegacy = RevisionFlowDeltaReport(
            base: bound.base,
            target: bound.target,
            files: bound.files,
            callGraph: bound.callGraph,
            diagnostics: bound.diagnostics
        )
        XCTAssertEqual(savedLegacy.concernScopeVersion, constructedLegacy.concernScopeVersion)
        XCTAssertNotEqual(savedLegacy, constructedLegacy)
    }

    func testExplicitNestedBindingFollowsTheDeclaringExtension() throws {
        let before = implementation.replacingOccurrences(of: "extension Box", with: "extension Outer.Cell")
        let nominal = "struct Outer<Item> {}\nextension Outer { struct "
        let sources = [file("Types.swift", type), file("Use.swift", before)]
        let binding = SwiftExtensionBinding(
            extensionLocation: .init(path: "Use.swift", utf8Offset: "extension ".utf8.count),
            nominalDeclaration: .init(path: "Outer.swift", utf8Offset: nominal.utf8.count)
        )
        let context = SwiftExtensionScopeContext(
            targetRevision: target,
            bindings: [binding],
            supplementalSources: [snapshot("Outer.swift", nominal + "Cell {} }")]
        )
        try assertItemReference(in: analyze(sources, context: context), expected: false)
        try assertItemReference(in: analyze(sources), expected: true)
    }

    func testStaleContextLeavesValidSameFileLookupAvailable() throws {
        let source = file("Use.swift", [nominal, implementation, type].joined(separator: "\n"))
        let extensionLocation = SwiftExtensionBinding.Location(
            path: source.path,
            utf8Offset: (nominal + "\nextension ").utf8.count
        )
        let binding = SwiftExtensionBinding(
            extensionLocation: extensionLocation,
            nominalDeclaration: .init(path: source.path, utf8Offset: 0)
        )
        let stale = SwiftExtensionScopeContext(targetRevision: base, bindings: [binding])
        let current = SwiftExtensionScopeContext(targetRevision: target, bindings: [binding])
        let baseline = try analyze([source])
        try assertItemReference(in: baseline, expected: false)
        XCTAssertEqual(try analyze([source], context: stale).concerns, baseline.concerns)
        try assertItemReference(in: analyze([source], context: current), expected: true)
    }

    func testSupplementalBudgetSkipsUnrelatedBindingsAndUnchangedExtensions() throws {
        let before = implementation + "\nextension Other {}\n" + type
        let source = file("Use.swift", before)
        let bindings = try [
            SwiftExtensionBinding(
                extensionLocation: .init(path: source.path, utf8Offset: "extension ".utf8.count),
                nominalDeclaration: .init(path: "Box.swift", utf8Offset: "struct ".utf8.count)
            ),
            SwiftExtensionBinding(
                extensionLocation: location(of: "Other", in: XCTUnwrap(source.new)),
                nominalDeclaration: .init(path: "A.swift", utf8Offset: "struct ".utf8.count)
            ),
            SwiftExtensionBinding(
                extensionLocation: .init(path: "Z.swift", utf8Offset: "extension ".utf8.count),
                nominalDeclaration: .init(path: "A.swift", utf8Offset: "struct ".utf8.count)
            )
        ]
        let context = SwiftExtensionScopeContext(
            targetRevision: target,
            bindings: bindings,
            supplementalSources: [
                snapshot("A.swift", "struct Other {}"),
                snapshot("Box.swift", nominal),
                snapshot("Z.swift", "extension Other {}")
            ]
        )
        let report = try analyze([source], context: context, limits: .init(maximumChangedFiles: 1))
        try assertItemReference(in: report, expected: false)
        XCTAssertEqual(report.files.map(\.path), ["Use.swift"])

        let analyzed = try analyze(
            [source, file("Box.swift", nominal)],
            context: context,
            limits: .init(maximumChangedFiles: 0)
        )
        try assertItemReference(in: analyzed, expected: false)
    }

    func testSupplementalDependenciesKeepVerifiedNamesWhenAncestorCannotLoad() throws {
        let before = implementation.replacingOccurrences(of: "extension Box", with: "extension Outer.Cell")
            .replacingOccurrences(of: "_ = item", with: "let parent: Parent? = nil\n        _ = (item, parent)")
        let source = file("Use.swift", before + "\n" + type + "\nstruct Parent { var value: Int }")
        let cell = snapshot("Cell.swift", "extension Outer { struct Cell<Item> {} }")
        let outer = snapshot("AOuter.swift", "struct Outer<Parent> {}")
        let context = try SwiftExtensionScopeContext(
            targetRevision: target,
            bindings: [
                SwiftExtensionBinding(
                    extensionLocation: .init(path: source.path, utf8Offset: "extension ".utf8.count),
                    nominalDeclaration: location(of: "Cell", in: cell)
                ),
                SwiftExtensionBinding(
                    extensionLocation: location(of: "Outer", in: cell),
                    nominalDeclaration: location(of: "Outer", in: outer)
                )
            ],
            supplementalSources: [outer, cell]
        )
        for budget in 0 ... 2 {
            let report = try analyze([source], context: context, limits: .init(maximumChangedFiles: budget))
            try assertItemReference(in: report, expected: budget == 0)
            try assertReference(to: "Parent", in: report, expected: budget < 2)
        }
    }

    func testSameFileLookupCanLeadToAnExplicitSupplementalAncestor() throws {
        let before = implementation.replacingOccurrences(of: "extension Box", with: "extension Outer.Cell")
        let source = file("Use.swift", "extension Outer { struct Cell {} }\n" + before + "\n" + type)
        let nominal = snapshot("Outer.swift", "struct Outer<Item> {}")
        let binding = try SwiftExtensionBinding(
            extensionLocation: .init(path: source.path, utf8Offset: "extension ".utf8.count),
            nominalDeclaration: location(of: "Outer", in: nominal)
        )
        let context = SwiftExtensionScopeContext(
            targetRevision: target,
            bindings: [binding],
            supplementalSources: [nominal]
        )
        try assertItemReference(in: analyze([source]), expected: true)
        try assertItemReference(in: analyze([source], context: context), expected: false)
    }

    func testSameFileNestedDeclarationKeepsOwnParametersWithoutAncestor() throws {
        let before = implementation.replacingOccurrences(of: "extension Box", with: "extension Outer.Cell")
        let source = file("Use.swift", "extension Outer { struct Cell<Item> {} }\n" + before)
        try assertItemReference(in: analyze([file("Types.swift", type), source]), expected: false)
    }

    func testVerifiedNestedDeclarationKeepsOwnParametersOutsideAncestorCycle() throws {
        let before = implementation.replacingOccurrences(of: "extension Box", with: "extension Outer.Cell")
            .replacingOccurrences(of: "_ = item", with: "let ancestor: Ancestor? = nil\n        _ = (item, ancestor)")
        let source = file("Use.swift", before)
        let nominals = snapshot("Cells.swift", """
        extension Outer { struct Cell<Item> {}; struct LoopA<Ancestor> {} }
        extension LoopA { struct LoopB<Ancestor> {} }
        """)
        let context = try SwiftExtensionScopeContext(
            targetRevision: target,
            bindings: [
                SwiftExtensionBinding(
                    extensionLocation: location(of: "Outer.Cell", after: "extension ", in: XCTUnwrap(source.new)),
                    nominalDeclaration: location(of: "Cell", after: "struct ", in: nominals)
                ),
                SwiftExtensionBinding(
                    extensionLocation: location(of: "Outer", after: "extension ", in: nominals),
                    nominalDeclaration: location(of: "LoopB", after: "struct ", in: nominals)
                ),
                SwiftExtensionBinding(
                    extensionLocation: location(of: "LoopA", after: "extension ", in: nominals),
                    nominalDeclaration: location(of: "LoopA", after: "struct ", in: nominals)
                )
            ],
            supplementalSources: [nominals]
        )
        let report = try analyze(
            [file("Types.swift", type + "\nstruct Ancestor { var value: Int }"), source],
            context: context
        )
        try assertItemReference(in: report, expected: false)
        try assertReference(to: "Ancestor", in: report, expected: true)
    }

    func testDuplicateAndOversizedSupplementalSourcesAreSkipped() throws {
        let sources = [file("Types.swift", type), file("Use.swift", implementation)]
        let binding = SwiftExtensionBinding(
            extensionLocation: .init(path: "Use.swift", utf8Offset: "extension ".utf8.count),
            nominalDeclaration: .init(path: "Box.swift", utf8Offset: "struct ".utf8.count)
        )
        let box = snapshot("Box.swift", nominal)
        let oversized = snapshot("Box.swift", nominal + "\n// " + String(repeating: "x", count: 512))
        let limits = AnalysisLimits(maximumBlobBytes: 256)
        for (supplementalSources, hasReference) in [([box], false), ([box, box], true), ([oversized], true)] {
            let context = SwiftExtensionScopeContext(
                targetRevision: target, bindings: [binding], supplementalSources: supplementalSources
            )
            try assertItemReference(in: analyze(sources, context: context, limits: limits), expected: hasReference)
        }
    }

    func testSupplementalSkipReasonsPrioritizeSnapshotValidationOverBudget() throws {
        let sources = [file("Types.swift", type), file("Use.swift", implementation)]
        let duplicate = snapshot("DuplicateSnapshot.swift", nominal)
        let wrongRevision = SourceSnapshot(
            path: "WrongRevision.swift", revision: base, language: .swift, text: nominal
        )
        let oversized = snapshot("OversizedSnapshot.swift", nominal + "\n// " + String(repeating: "x", count: 512))
        let valid = snapshot("ValidSnapshot.swift", nominal)
        let dependencies: [(String, [SourceSnapshot]?, SwiftExtensionScopeContext.SupplementalSkipReason)] = [
            ("MissingSnapshot.swift", nil, .missingSnapshot),
            (duplicate.path, [duplicate, duplicate], .duplicateSnapshots),
            (wrongRevision.path, [wrongRevision], .snapshotMismatch),
            (oversized.path, [oversized], .oversizedSnapshot),
            (valid.path, [valid], .exhaustedBudget)
        ]
        let limits = AnalysisLimits(maximumChangedFiles: 0, maximumBlobBytes: 256)
        for (path, snapshots, reason) in dependencies {
            let binding = SwiftExtensionBinding(
                extensionLocation: .init(path: "Use.swift", utf8Offset: "extension ".utf8.count),
                nominalDeclaration: .init(path: path, utf8Offset: "struct ".utf8.count)
            )
            let context = SwiftExtensionScopeContext(
                targetRevision: target, bindings: [binding], supplementalSources: snapshots ?? []
            )
            XCTAssertEqual(
                context.supplementalSnapshot(from: snapshots, limits: limits, remaining: limits.maximumChangedFiles),
                .failure(reason),
                path
            )
            try assertItemReference(in: analyze(sources, context: context, limits: limits), expected: true)
        }
    }

    func testUnresolvableBindingsKeepOrdinaryTypeReferences() throws {
        let sources = [file("Types.swift", type), file("Use.swift", implementation)]
        let extensionLocation = SwiftExtensionBinding.Location(path: "Use.swift", utf8Offset: "extension ".utf8.count)
        let binding = SwiftExtensionBinding(
            extensionLocation: extensionLocation,
            nominalDeclaration: .init(path: "Box.swift", utf8Offset: "struct ".utf8.count)
        )
        let wrongOffset = SwiftExtensionBinding(
            extensionLocation: extensionLocation,
            nominalDeclaration: .init(path: "Box.swift", utf8Offset: 0)
        )
        let supplemental = [snapshot("Box.swift", nominal)]
        let contexts = [
            SwiftExtensionScopeContext(targetRevision: base, bindings: [binding], supplementalSources: supplemental),
            SwiftExtensionScopeContext(targetRevision: target, bindings: [binding]),
            SwiftExtensionScopeContext(
                targetRevision: target,
                bindings: [wrongOffset],
                supplementalSources: supplemental
            ),
            SwiftExtensionScopeContext(
                targetRevision: target, bindings: [binding, wrongOffset], supplementalSources: supplemental
            ),
            SwiftExtensionScopeContext(
                targetRevision: target,
                bindings: [binding],
                supplementalSources: [SourceSnapshot(
                    path: "Box.swift",
                    revision: base,
                    language: .swift,
                    text: nominal
                )]
            )
        ]
        for context in contexts {
            try assertItemReference(in: analyze(sources, context: context), expected: true)
        }
        let cycle = SwiftExtensionBinding(
            extensionLocation: .init(path: "Box.swift", utf8Offset: "extension ".utf8.count),
            nominalDeclaration: .init(path: "Box.swift", utf8Offset: "extension Again { struct ".utf8.count)
        )
        let cyclic = SwiftExtensionBinding(
            extensionLocation: extensionLocation,
            nominalDeclaration: cycle.nominalDeclaration
        )
        let context = SwiftExtensionScopeContext(
            targetRevision: target,
            bindings: [cyclic, cycle],
            supplementalSources: [snapshot("Box.swift", "extension Again { struct Box<Item> {} }")]
        )
        try assertItemReference(in: analyze(sources, context: context), expected: true)
    }

    func testUnversionedReportsRecoverOnlySwiftExtensionScopes() throws {
        let source = file("Use.swift", implementation)
        let report = try analyze([file("Types.swift", type), source])
        let render = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "render" }?.new)
        var staleScopes = try XCTUnwrap(report.concernTypeScopes)
        staleScopes[render.path]?[render.body.id.rawValue] = ["Item"]
        let previous = withStoredScopes(report, scopes: staleScopes)
        let decoded = try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: JSONEncoder().encode(previous))
        let seen = Mutex<[String]>([])
        let grouper = HeuristicConcernGrouper(parseTarget: { snapshot in
            seen.withLock { $0.append(snapshot.path) }
            return try SourceSyntaxParser().parse(snapshot)
        })
        XCTAssertEqual(grouper.concerns(for: decoded), report.concerns)
        XCTAssertEqual(seen.withLock { $0 }, ["Use.swift"])
        try assertItemReference(in: decoded.with(concerns: grouper.concerns(for: decoded)), expected: true)
    }

    func testLegacyRecoveryKeepsSavedScopeWhenParserExceedsItsLimit() throws {
        let before = implementation.replacingOccurrences(of: "Item", with: "Config")
        let source = file("Use.swift", "struct Box {}\nstruct Config { var value: Int }\n" + before)
        let report = try analyze([source])
        try assertReference(to: "Config", in: report, expected: true)
        let render = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "render" }?.new)
        let saved = try XCTUnwrap(report.concernTypeScopes)
        XCTAssertEqual(saved[render.path]?[render.body.id.rawValue], [])
        let limits = AnalysisLimits(maximumSyntaxNodesPerFile: 16)
        let failures = Mutex<[SourceSyntaxParserError]>([])
        let grouper = HeuristicConcernGrouper(parseTarget: { snapshot in
            do {
                return try SourceSyntaxParser().parse(snapshot, limits: limits)
            } catch let error as SourceSyntaxParserError {
                failures.withLock { $0.append(error) }
                throw error
            }
        })
        let previous = withStoredScopes(report, scopes: saved)
        XCTAssertEqual(grouper.concerns(for: previous), report.concerns)
        XCTAssertEqual(grouper.concerns(for: previous), report.concerns)
        XCTAssertEqual(failures.withLock { $0 }, [.nodeLimitExceeded(limit: limits.maximumSyntaxNodesPerFile)])
    }

    private func assertItemReference(in report: RevisionFlowDeltaReport, expected: Bool) throws {
        try assertReference(to: "Item", in: report, expected: expected)
    }

    private func assertReference(
        to name: String, in report: RevisionFlowDeltaReport, expected: Bool, message: String = ""
    ) throws {
        let render = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "render" }?.entityID)
        let type = try XCTUnwrap(report.entityChanges.first { $0.new?.name == name }?.entityID)
        let link = FlowConcernLink(from: render, to: type, reason: .reference)
        XCTAssertEqual(try XCTUnwrap(report.concerns).flatMap(\.links).contains(link), expected, message)
    }

    private func withStoredScopes(
        _ report: RevisionFlowDeltaReport, scopes: ConcernTypeScopes, version: Int? = nil
    ) -> RevisionFlowDeltaReport {
        RevisionFlowDeltaReport(
            base: report.base,
            target: report.target,
            files: report.files,
            callGraph: report.callGraph,
            diagnostics: report.diagnostics,
            concerns: report.concerns,
            concernTypeScopes: scopes,
            concernScopeVersion: version
        )
    }

    private func location(
        of name: String, after prefix: String = "", in snapshot: SourceSnapshot
    ) throws -> SwiftExtensionBinding.Location {
        let marker = prefix + name
        let range = try XCTUnwrap(snapshot.text.range(of: marker), "Missing '\(marker)' in \(snapshot.path)")
        let offset = snapshot.text[..<range.lowerBound].utf8.count + prefix.utf8.count
        return .init(path: snapshot.path, utf8Offset: offset)
    }

    private func snapshot(_ path: String, _ text: String) -> SourceSnapshot {
        SourceSnapshot(path: path, revision: target, language: .swift, text: text)
    }

    private func file(_ path: String, _ text: String) -> FileComparison {
        let updated = text.replacingOccurrences(of: "value: Int", with: "value: Int64")
            .replacingOccurrences(of: "return 1", with: "return 2")
        return FileComparison(
            old: SourceSnapshot(path: path, revision: base, language: .swift, text: text),
            new: snapshot(path, updated)
        )
    }

    private func analyze(
        _ files: [FileComparison],
        context: SwiftExtensionScopeContext? = nil,
        limits: AnalysisLimits = .default
    ) throws -> RevisionFlowDeltaReport {
        let comparison = RevisionComparison(base: base, target: target, files: files)
        if let context {
            return try FlowDeltaAnalyzer().analyze(comparison, limits: limits, swiftExtensionScopes: context)
        }
        return try FlowDeltaAnalyzer().analyze(comparison, limits: limits)
    }
}
