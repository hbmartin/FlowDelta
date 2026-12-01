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

    func testSameFileLookupExcludesLocalAndConditionalDeclarations() throws {
        for declaration in [
            "func local() { struct Box<Item> {} }",
            "#if FEATURE\nstruct Box<Item> {}\n#endif",
            "#if FIRST\nstruct Box<Item> {}\n#else\nstruct Box {}\n#endif"
        ] {
            let report = try analyze([file("Scope.swift", [type, declaration, implementation].joined(separator: "\n"))])
            try assertItemReference(in: report, expected: true)
        }
    }

    func testExplicitBindingUsesSupplementalFileAndSurvivesJSONRoundTrip() throws {
        let sources = [file("Types.swift", type), file("Use.swift", implementation)]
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
        try assertItemReference(in: report, expected: false)
        let restored = try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: JSONEncoder().encode(report))
        let regrouped = HeuristicConcernGrouper(parseTarget: { _ in
            XCTFail("Regrouping a current report should use persisted scopes")
            throw SourceSyntaxParserError.parserInitialization
        }).concerns(for: restored)
        XCTAssertEqual(regrouped, report.concerns)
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
        let context = SwiftExtensionScopeContext(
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
        let binding = SwiftExtensionBinding(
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
        let previous = unversioned(report, scopes: staleScopes)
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

    func testLegacyRecoveryKeepsSavedScopeAboveDefaultSyntaxLimit() throws {
        // Distribute comments across declarations to create nodes without a prohibitively wide syntax root.
        let comments = String(repeating: "// filler\n", count: 500)
        let padding = (0 ..< 200).map { "func filler\($0)() {\n\(comments)}\n" }.joined()
        let before = implementation.replacingOccurrences(of: "Item", with: "Config")
        let source = file("Use.swift", "struct Box {}\nstruct Config { var value: Int }\n" + before + "\n" + padding)
        let report = try analyze([source], limits: .init(maximumSyntaxNodesPerFile: 130_000))
        try assertReference(to: "Config", in: report, expected: true)
        let render = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "render" }?.new)
        let saved = try XCTUnwrap(report.concernTypeScopes)
        XCTAssertEqual(saved[render.path]?[render.body.id.rawValue], [])
        let hitLimit = Mutex(false)
        let grouper = HeuristicConcernGrouper(parseTarget: { snapshot in
            do {
                return try SourceSyntaxParser().parse(snapshot)
            } catch let error as SourceSyntaxParserError {
                hitLimit.withLock { $0 = error == .nodeLimitExceeded(limit: 100_000) }
                throw error
            }
        })
        XCTAssertEqual(grouper.concerns(for: unversioned(report, scopes: saved)), report.concerns)
        XCTAssertTrue(hitLimit.withLock { $0 })
    }

    private func assertItemReference(in report: RevisionFlowDeltaReport, expected: Bool) throws {
        try assertReference(to: "Item", in: report, expected: expected)
    }

    private func assertReference(to name: String, in report: RevisionFlowDeltaReport, expected: Bool) throws {
        let render = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "render" }?.entityID)
        let type = try XCTUnwrap(report.entityChanges.first { $0.new?.name == name }?.entityID)
        let link = FlowConcernLink(from: render, to: type, reason: .reference)
        XCTAssertEqual(try XCTUnwrap(report.concerns).flatMap(\.links).contains(link), expected)
    }

    private func unversioned(_ report: RevisionFlowDeltaReport, scopes: ConcernTypeScopes) -> RevisionFlowDeltaReport {
        RevisionFlowDeltaReport(
            base: report.base,
            target: report.target,
            files: report.files,
            callGraph: report.callGraph,
            diagnostics: report.diagnostics,
            concerns: report.concerns,
            concernTypeScopes: scopes,
            concernScopeVersion: nil
        )
    }

    private func location(of name: String, in snapshot: SourceSnapshot) -> SwiftExtensionBinding.Location {
        let offset = snapshot.text.range(of: name).map { snapshot.text[..<$0.lowerBound].utf8.count } ?? -1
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
