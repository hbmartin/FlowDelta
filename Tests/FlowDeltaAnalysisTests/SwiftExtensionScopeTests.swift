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
        let previous = RevisionFlowDeltaReport(
            base: report.base,
            target: report.target,
            files: report.files,
            callGraph: report.callGraph,
            diagnostics: report.diagnostics,
            concerns: report.concerns,
            concernTypeScopes: staleScopes,
            concernScopeVersion: nil
        )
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

    private func assertItemReference(in report: RevisionFlowDeltaReport, expected: Bool) throws {
        let render = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "render" }?.entityID)
        let item = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "Item" }?.entityID)
        let link = FlowConcernLink(from: render, to: item, reason: .reference)
        XCTAssertEqual(try XCTUnwrap(report.concerns).flatMap(\.links).contains(link), expected)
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
        _ files: [FileComparison], context: SwiftExtensionScopeContext? = nil
    ) throws -> RevisionFlowDeltaReport {
        let comparison = RevisionComparison(base: base, target: target, files: files)
        if let context {
            return try FlowDeltaAnalyzer().analyze(comparison, swiftExtensionScopes: context)
        }
        return try FlowDeltaAnalyzer().analyze(comparison)
    }
}
