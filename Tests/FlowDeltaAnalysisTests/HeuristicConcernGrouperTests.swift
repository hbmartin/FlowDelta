@testable import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaParse
import Foundation
import Synchronization
import XCTest

final class HeuristicConcernGrouperTests: XCTestCase {
    func testThrowingRegroupReportsCancellation() async throws {
        let report = try analyze([(
            "Value.swift",
            "func value() -> Int { return 1 }",
            "func value() -> Int { return 2 }"
        )]).with(concerns: nil)
        let grouper = HeuristicConcernGrouper()
        let regroup: (RevisionFlowDeltaReport) throws(CancellationError) -> [FlowConcern] = grouper.regroupedConcerns
        XCTAssertFalse(try regroup(report).isEmpty)

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try regroup(report)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Expected regrouping to throw on task cancellation")
        } catch is CancellationError {}
    }

    func testEmptyRegroupEncodesAnEmptyArrayForConcerns() throws {
        let report = RevisionFlowDeltaReport(base: .init("base"), target: .init("target"), files: [])
        let encoder = JSONEncoder()
        let ungroupedJSON = try JSONSerialization.jsonObject(with: encoder.encode(report)) as? [String: Any]
        XCTAssertNil(try XCTUnwrap(ungroupedJSON)["concerns"])

        let grouped = try report.with(concerns: HeuristicConcernGrouper().regroupedConcerns(for: report))
        XCTAssertEqual(grouped.concerns, [])
        let groupedJSON = try JSONSerialization.jsonObject(with: encoder.encode(grouped)) as? [String: Any]
        let concerns = try XCTUnwrap(groupedJSON)["concerns"] as? [Any]
        XCTAssertEqual(concerns?.count, 0)
    }

    func testCancelledPublicRegroupReturnsSavedConcernsOrEmptyList() async throws {
        let report = try analyze([(
            "Value.swift",
            "func value() -> Int { return 1 }",
            "func value() -> Int { return 2 }"
        )])
        let original = try XCTUnwrap(report.concerns?.first)
        let sentinel = FlowConcern(
            id: original.id,
            kind: original.kind,
            title: "Previously saved concern",
            memberIDs: original.memberIDs,
            links: original.links
        )
        let saved = unversioned(report).with(concerns: [sentinel])
        XCTAssertEqual(HeuristicConcernGrouper().concerns(for: saved), report.concerns)
        XCTAssertNotEqual(saved.concerns, report.concerns)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let grouper = HeuristicConcernGrouper()
            return (grouper.concerns(for: saved), grouper.concerns(for: saved.with(concerns: nil)))
        }
        let (withSaved, withoutSaved) = await cancelled.value
        XCTAssertEqual(withSaved, saved.concerns)
        XCTAssertTrue(withoutSaved.isEmpty)
    }

    func testCancellationDuringRecoveryStopsNewParsesAndDiscardsInFlightFacts() async throws {
        let report = try analyzeSwiftExtensions()
        let previous = try unversionedWithSavedScopes(report)
        let attempts = Mutex(0)
        let grouper = HeuristicConcernGrouper(parseTarget: { snapshot in
            let attempt = attempts.withLock {
                $0 += 1
                return $0
            }
            if attempt == 1 {
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return try SourceSyntaxParser().parse(snapshot)
        })
        let cancelled = Task { try grouper.regroupedConcerns(for: previous) }
        do {
            _ = try await cancelled.value
            XCTFail("Expected recovery to throw on task cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(attempts.withLock { $0 }, 1)

        XCTAssertEqual(try grouper.regroupedConcerns(for: previous), report.concerns)
        XCTAssertEqual(attempts.withLock { $0 }, 3)
    }

    func testCancelledCompatibilityRegroupWithoutSavedScopesReturnsEmptyAndRetries() async throws {
        let report = try analyzeSwiftExtensions()
        let previous = unversioned(report).with(concerns: nil)
        let attempts = Mutex(0)
        let grouper = HeuristicConcernGrouper(parseTarget: { snapshot in
            let first = attempts.withLock {
                $0 += 1
                return $0 == 1
            }
            if first {
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return try SourceSyntaxParser().parse(snapshot)
        })

        let cancelled = Task { grouper.concerns(for: previous) }
        let result = await cancelled.value
        XCTAssertTrue(result.isEmpty)
        XCTAssertEqual(attempts.withLock { $0 }, 1)

        XCTAssertEqual(grouper.concerns(for: previous), report.concerns)
        XCTAssertEqual(attempts.withLock { $0 }, 3)
    }

    func testGoAndSwiftTypeReferencesJoinChanges() throws {
        let fixtures: [(String, SourceLanguage, String, String)] = [
            ("config.go", .go, """
            package p
            type Config struct { Timeout int }
            func configure() int { use(Config{Timeout: 5}); return 1 }
            """, "Timeout int"),
            ("price.swift", .swift, """
            struct Price { let amount: Int }
            func cost() -> Int { let price: Price = get(); use(price); return 1 }
            """, "amount: Int")
        ]
        for (path, language, old, field) in fixtures {
            let new = old.replacingOccurrences(of: field, with: field + "64")
                .replacingOccurrences(of: "return 1", with: "return 2")
            let report = try analyze(path: path, language: language, old: old, new: new)
            let concern = try XCTUnwrap(report.concerns?.first)
            XCTAssertEqual(report.concerns?.count, 1, path)
            XCTAssertEqual(concern.memberIDs.count, 2, path)
            XCTAssertEqual(concern.links.map(\.reason), [.reference], path)
        }
    }

    func testTypeScriptLocalTypeBindingsDoNotLinkAnExternalTypeOfTheSameName() throws {
        let fixtures: [(String, String, String)] = [
            ("Item", "function render<Item>(value: Item)", "const copy = value as Item;"),
            ("KeyName", "function render<Shape>()", "type Local = { [KeyName in keyof Shape]: KeyName };"),
            (
                "Element",
                "function render<Shape>()",
                "type Local = Shape extends Array<infer Element> ? Element : never;"
            )
        ]
        for (type, declaration, body) in fixtures {
            let old = "interface \(type) { amount: number }\n\(declaration) { \(body) return 1; }"
            let new = old.replacingOccurrences(of: "amount: number", with: "amount: string")
                .replacingOccurrences(of: "return 1", with: "return 2")
            let report = try analyze(path: "scope.ts", language: .typescript, old: old, new: new)
            XCTAssertEqual(report.concerns?.count, 2, type)
            XCTAssertTrue(report.isTangled, type)
            XCTAssertEqual(HeuristicConcernGrouper().concerns(for: report), report.concerns, type)
        }

        let old = """
        interface Element { amount: number }
        function render<Shape>() {
            type Local = Shape extends Array<infer Element> ? Element : Element;
            return 1;
        }
        """
        let new = old.replacingOccurrences(of: "amount: number", with: "amount: string")
            .replacingOccurrences(of: "return 1", with: "return 2")
        let report = try analyze(path: "scope.ts", language: .typescript, old: old, new: new)
        XCTAssertEqual(report.concerns?.count, 1, "The false branch reads the external type")
        XCTAssertEqual(report.concerns?.first?.links.map(\.reason), [.reference])
    }

    func testExecutableInterpolationsLinkConcernsAcrossLanguages() throws {
        let fixtures: [(String, SourceLanguage, String)] = [
            ("template.js", .javascript, "const LIMIT = 1;\nfunction show() { return `old:${LIMIT}`; }"),
            ("template.ts", .typescript, "const LIMIT = 1;\nfunction show() { return `old:${LIMIT}`; }"),
            ("Text.swift", .swift, #"let LIMIT = 1; func show() -> String { return "old:\(LIMIT)" }"#),
            ("format.py", .python, "class Limits:\n    width = 1\ndef show():\n    return f'old:{1:{Limits.width}}'")
        ]
        for (path, language, old) in fixtures {
            let new = old.replacingOccurrences(of: " = 1", with: " = 2")
                .replacingOccurrences(of: "old:", with: "new:")
            let report = try analyze(path: path, language: language, old: old, new: new)
            let concerns = try XCTUnwrap(report.concerns)
            XCTAssertEqual(concerns.map(\.kind), [.behavioral], path)
            XCTAssertEqual(concerns.first?.memberIDs.count, 2, path)
            XCTAssertEqual(concerns.first?.links.map(\.reason), [.reference], path)
        }
    }

    func testTemplateTextStillDoesNotCreateAReference() throws {
        let report = try analyze(
            path: "template.js",
            language: .javascript,
            old: "const LIMIT = 1;\nfunction show(other) { return `old:${other}`; }",
            new: "const LIMIT = 2;\nfunction show(other) { return `LIMIT:${other}`; }"
        )
        XCTAssertEqual(report.concerns?.map(\.kind), [.behavioral, .behavioral])
        XCTAssertTrue(report.isTangled)
    }

    func testTypeScriptAnnotationLinksAnInterfaceAndAFunction() throws {
        let report = try analyze(
            path: "price.ts",
            language: .typescript,
            old: """
            interface Price { cents: number }
            function cost() { let item: Price | null = null; return item; }
            """,
            new: """
            interface Price { cents: string }
            function cost() { let item: Price | null = null; return item ?? 1; }
            """
        )
        let concerns = try XCTUnwrap(report.concerns)
        XCTAssertEqual(concerns.map(\.kind), [.behavioral])
        let price = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "Price" }?.entityID)
        let cost = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "cost" }?.entityID)
        XCTAssertEqual(concerns.first?.links, [FlowConcernLink(from: cost, to: price, reason: .reference)])
    }

    func testLiteralTextDoesNotLinkBehavioralConcerns() throws {
        let report = try analyze(
            path: "view.jsx",
            language: .javascript,
            old: "function fetch() { return 1 }\nfunction show() { return <p>load</p> }",
            new: "function fetch() { return 2 }\nfunction show() { return <p>fetch</p> }"
        )
        XCTAssertEqual(report.concerns?.map(\.kind), [.behavioral, .behavioral])
        XCTAssertTrue(report.isTangled)
    }

    func testNestedContainersFollowTheBehavioralDescendant() throws {
        let report = try analyze([(
            "Nested.swift",
            "struct Outer { struct Inner { func read() -> Int { return 1 } } }",
            "struct Outer { struct Inner { func read() -> Int { return 2 } } }"
        )])
        XCTAssertEqual(report.concerns?.map(\.kind), [.behavioral])
        XCTAssertEqual(report.concerns?.first?.memberIDs.count, 3)
    }

    func testUnrelatedChangesInSeparateFilesAreATangledRevision() throws {
        let report = try analyze([
            ("A.swift", "func alpha() -> Int {\n    return 1\n}\n", "func alpha() -> Int {\n    return 2\n}\n"),
            ("B.swift", "func beta() -> Int {\n    return 1\n}\n", "func beta() -> Int {\n    return 3\n}\n")
        ])
        let concerns = try XCTUnwrap(report.concerns)
        XCTAssertEqual(concerns.map(\.kind), [.behavioral, .behavioral])
        XCTAssertEqual(concerns.map(\.title), ["`alpha`", "`beta`"])
        XCTAssertTrue(report.isTangled)
        let beta = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "beta" })
        XCTAssertEqual(report.concern(containing: beta)?.title, "`beta`")
    }

    func testCallsAndReferencesJoinChangedEntities() throws {
        let report = try analyze([
            (
                "A.swift",
                "func caller() -> Int {\n    return 1\n}\n",
                "func caller() -> Int {\n    return callee() + 1\n}\n"
            ),
            ("B.swift", "", "func callee() -> Int {\n    return 2\n}\n"),
            ("C.swift", "", "struct Price {\n    let cents: Int\n}\n"),
            (
                "D.swift",
                "func charge() -> Int {\n    return 0\n}\n",
                "func charge() -> Int {\n    let price = Price(cents: 3)\n    return price.cents\n}\n"
            )
        ])
        let concerns = try XCTUnwrap(report.concerns)
        XCTAssertEqual(concerns.count, 2, concerns.map(\.title).description)
        XCTAssertEqual(concerns.map(\.title), ["`caller` and 1 related change", "`Price` and 1 related change"])
        XCTAssertEqual(concerns[0].links.map(\.reason), [.call])
        XCTAssertEqual(concerns[1].links.map(\.reason), [.reference])
        XCTAssertTrue(report.isTangled)
    }

    func testMembersOfOneTypeJoinAndAnUnchangedTypeBodyComesWithThem() throws {
        let report = try analyze([(
            "Cart.swift",
            "struct Cart {\n    func total() -> Int {\n        return 1\n    }\n"
                + "    func count() -> Int {\n        return 2\n    }\n}\n",
            "struct Cart {\n    func total() -> Int {\n        return 10\n    }\n"
                + "    func count() -> Int {\n        return 20\n    }\n}\n"
        )])
        let concerns = try XCTUnwrap(report.concerns)
        XCTAssertEqual(concerns.count, 1)
        XCTAssertEqual(concerns[0].title, "`Cart` and 2 related changes")
        XCTAssertEqual(Set(concerns[0].links.map(\.reason)), [.sameType, .container])
        XCTAssertFalse(report.isTangled)
    }

    func testATypeWithItsOwnChangeIsBehavioralAndJoinsItsMembers() throws {
        let report = try analyze([(
            "Cart.swift",
            "struct Cart {\n    func total() -> Int {\n        return 1\n    }\n}\n",
            "struct Cart {\n    var discount = 0\n    func total() -> Int {\n        return 1 - 2\n    }\n}\n"
        )])
        let concerns = try XCTUnwrap(report.concerns)
        XCTAssertEqual(concerns.map(\.kind), [.behavioral])
        XCTAssertEqual(concerns[0].memberIDs.count, 2)
        XCTAssertEqual(concerns[0].links.map(\.reason), [.sameType])
    }

    func testCosmeticAndRefactoringChangesFormTheirOwnGroups() throws {
        let report = try analyze([
            (
                "A.swift",
                "func tidy(x: Int) -> Int {\n    if (x > 0) { return 1 }\n    return x\n}\n",
                "func tidy(x: Int) -> Int {\n    if x > 0 { return 1 }\n    return x\n}\n"
            ),
            (
                "B.swift",
                "func bump(x: Int) -> Int {\n    var y = x\n    y = y + 1\n    return y\n}\n",
                "func bump(x: Int) -> Int {\n    var y = x\n    y += 2\n    return y\n}\n"
            ),
            ("C.swift", "func before() -> Int {\n    return 42\n}\n", "func after() -> Int {\n    return 42\n}\n"),
            (
                "D.swift",
                "struct Box {\n    func open() -> Int {\n        return /* stored */ value\n    }\n}\n",
                "struct Box {\n    func open() -> Int {\n        return value\n    }\n}\n"
            )
        ])
        let concerns = try XCTUnwrap(report.concerns)
        XCTAssertEqual(concerns.map(\.kind), [.behavioral, .refactoring, .cosmetic])
        let names = { (concern: FlowConcern) in
            Set(concern.memberIDs.compactMap { id in report.entityChanges.first { $0.entityID == id }?.new?.name })
        }
        XCTAssertEqual(names(concerns[0]), ["bump"])
        XCTAssertEqual(names(concerns[1]), ["after"])
        XCTAssertEqual(names(concerns[2]), ["tidy", "open", "Box"], "A container goes with its cosmetic member")
        XCTAssertFalse(report.isTangled)
    }

    func testARenameIsRefactoringOnlyWhileItsSignatureStays() throws {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        let report = try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: base,
            target: target,
            files: [FileComparison(
                old: SourceSnapshot(
                    path: "a.py",
                    revision: base,
                    language: .python,
                    text: "def price(base=1):\n    return base * 2\n\ndef label():\n    return 'x'\n"
                ),
                new: SourceSnapshot(
                    path: "a.py",
                    revision: target,
                    language: .python,
                    text: "def price(base=2):\n    return base * 2\n\ndef title():\n    return 'x'\n"
                )
            )]
        ))
        let price = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "price" })
        let title = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "title" })
        XCTAssertEqual(price.kind, .modified, "A changed parameter clause in place edits the declaration")
        XCTAssertEqual(price.confidence?.tier, .signature)
        XCTAssertEqual(HeuristicConcernGrouper.classify(price, function: nil, in: []), .behavioral)
        XCTAssertEqual(HeuristicConcernGrouper.classify(title, function: nil, in: []), .refactoring)
        XCTAssertEqual(report.concern(containing: price)?.kind, .behavioral)
    }

    func testATypesOwnLiteralsCompareExactly() throws {
        let report = try analyze([(
            "Label.swift",
            "struct Label {\n    var text = \" a \"\n    func size() -> Int {\n        return 1\n    }\n}\n",
            "struct Label {\n    var text = \"a\"\n    func size() -> Int {\n        return 2\n    }\n}\n"
        )])
        let label = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "Label" })
        XCTAssertEqual(
            HeuristicConcernGrouper.classify(label, function: nil, in: report.entityChanges),
            .behavioral,
            "The field's initial value changed inside the quotes"
        )
        XCTAssertEqual(report.concern(containing: label)?.kind, .behavioral)
    }

    func testADeclarationHeaderChangeIsBehavioralEvenWhenTheBodyStays() throws {
        let report = try analyze(
            path: "a.py",
            language: .python,
            old: "def before():\n    return 1\n\ndef load():\n    return 2\n\ndef label():\n    return 'x'\n",
            new: "async def after():\n    return 1\n\nasync def load():\n    return 2\n\ndef title():\n    return 'x'\n"
        )
        let after = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "after" })
        let load = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "load" })
        let title = try XCTUnwrap(report.entityChanges.first { $0.new?.name == "title" })
        XCTAssertEqual(after.kind, .renamed)
        XCTAssertEqual(
            HeuristicConcernGrouper.classify(after, function: nil, in: []),
            .behavioral,
            "The renamed function became a coroutine function"
        )
        XCTAssertEqual(load.kind, .modified, "Adding async changes the declaration in place")
        XCTAssertEqual(HeuristicConcernGrouper.classify(title, function: nil, in: []), .refactoring)

        let swift = try analyze([(
            "A.swift",
            "func read() -> Int {\n    return 1\n}\n\nstruct Box {\n    func open() {}\n}\n",
            "func read() async -> Int {\n    return 1\n}\n\nstruct Box: Sendable {\n    func open() {}\n}\n"
        )])
        XCTAssertEqual(swift.entityChanges.first { $0.new?.name == "read" }?.kind, .modified)
        let box = try XCTUnwrap(swift.entityChanges.first { $0.new?.name == "Box" })
        XCTAssertEqual(box.kind, .modified, "A new conformance changes the type")
        XCTAssertEqual(HeuristicConcernGrouper.classify(box, function: nil, in: swift.entityChanges), .behavioral)
    }

    func testARenameWithABodyChangeIsBehavioral() {
        let change = EntityChange(kind: .renamed, old: nil, new: nil, confidence: nil)
        XCTAssertEqual(HeuristicConcernGrouper.classify(change, function: nil, in: []), .behavioral)
        XCTAssertNil(HeuristicConcernGrouper().concerns(for: RevisionFlowDeltaReport(
            base: RevisionIdentity("a"), target: RevisionIdentity("b"), files: []
        )).first)
    }

    func testReportsWithoutConcernsStillDecode() throws {
        let json = #"{"base":{"value":"a"},"target":{"value":"b"},"files":[],"diagnostics":[]}"#
        let report = try JSONDecoder().decode(RevisionFlowDeltaReport.self, from: Data(json.utf8))
        XCTAssertNil(report.concerns)
        XCTAssertFalse(report.isTangled)
    }

    func testReferencesAreBareIdentifiersOnly() {
        let tokens = [
            "let",
            "x",
            ":",
            "Price",
            "=",
            "make",
            "(",
            "package",
            ":",
            "1",
            ",",
            "other",
            ".",
            "total",
            ")",
            "_y2"
        ]
        XCTAssertEqual(HeuristicConcernGrouper.references(in: tokens), ["let", "Price", "make", "other", "_y2"])
        XCTAssertEqual(HeuristicConcernGrouper.references(in: ["f", "(", "key", "=", "1", ")", "\"text\""]), ["f"])
    }

    func testUnionFindJoinsOnceAndTracksSizes() {
        var sets = UnionFind(count: 4)
        XCTAssertTrue(sets.union(0, 1))
        XCTAssertFalse(sets.union(1, 0))
        XCTAssertTrue(sets.union(2, 1))
        XCTAssertEqual(sets.size(of: 2), 3)
        XCTAssertEqual(sets.size(of: 3), 1)
        XCTAssertEqual(sets.find(0), sets.find(2))
    }

    private func analyze(
        path: String,
        language: SourceLanguage,
        old: String,
        new: String
    ) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [FileComparison(
            old: SourceSnapshot(path: path, revision: base, language: language, text: old),
            new: SourceSnapshot(path: path, revision: target, language: language, text: new)
        )]))
    }

    private func analyze(_ files: [(path: String, old: String, new: String)]) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: files.map { file in
            FileComparison(
                old: file.old.isEmpty ? nil : SourceSnapshot(
                    path: file.path,
                    revision: base,
                    language: .swift,
                    text: file.old
                ),
                new: SourceSnapshot(path: file.path, revision: target, language: .swift, text: file.new)
            )
        }))
    }

    private func unversioned(_ report: RevisionFlowDeltaReport) -> RevisionFlowDeltaReport {
        RevisionFlowDeltaReport(
            base: report.base,
            target: report.target,
            files: report.files,
            callGraph: report.callGraph,
            diagnostics: report.diagnostics,
            concerns: report.concerns
        )
    }

    private func analyzeSwiftExtensions() throws -> RevisionFlowDeltaReport {
        try analyze(["First", "Second"].map { name in
            let source = "struct \(name)<Item> {}\nextension \(name) { func value() -> Int { return 1 } }"
            return ("\(name).swift", source, source.replacingOccurrences(of: "return 1", with: "return 2"))
        })
    }

    private func unversionedWithSavedScopes(_ report: RevisionFlowDeltaReport) throws -> RevisionFlowDeltaReport {
        let scopes = try XCTUnwrap(report.concernTypeScopes)
        return RevisionFlowDeltaReport(
            base: report.base,
            target: report.target,
            files: report.files,
            callGraph: report.callGraph,
            diagnostics: report.diagnostics,
            concerns: nil,
            concernTypeScopes: scopes,
            concernScopeVersion: nil
        )
    }
}

extension HeuristicConcernGrouperTests {
    func testPublicRegroupCancellationDiscardsPendingFallbackNotices() async throws {
        let report = try analyzeSwiftExtensions()
        let previous = try unversionedWithSavedScopes(report)
        let stored = try XCTUnwrap(previous.concernTypeScopes)
        let diagnostics = Mutex<[TypeScopeCache.FallbackDiagnostic]>([])
        let attempts = Mutex(0)
        let completedGroupings = Mutex(0)
        let grouper = HeuristicConcernGrouper(
            parseTarget: { _ in
                attempts.withLock { $0 += 1 }
                throw SourceSyntaxParserError.nodeLimitExceeded(limit: 2)
            },
            reportFallback: { diagnostic in diagnostics.withLock { $0.append(diagnostic) } },
            didGroupConcerns: {
                let first = completedGroupings.withLock {
                    $0 += 1
                    return $0 == 1
                }
                if first {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        )
        let cancelled = Task { try grouper.regroupedConcerns(for: previous) }
        do {
            _ = try await cancelled.value
            XCTFail("Expected cancellation after scope recovery to prevent returning concerns")
        } catch is CancellationError {}
        XCTAssertEqual(attempts.withLock { $0 }, 2)
        XCTAssertEqual(completedGroupings.withLock { $0 }, 1)
        XCTAssertTrue(diagnostics.withLock { $0.isEmpty })

        XCTAssertEqual(try grouper.regroupedConcerns(for: previous), report.concerns)
        let emitted = diagnostics.withLock { $0 }
        XCTAssertEqual(emitted.count, 3)
        for (path, scopes) in stored {
            XCTAssertTrue(emitted.contains(.file(path: path, declarations: scopes.count)))
        }
        let declarations = stored.values.reduce(0) { $0 + $1.count }
        XCTAssertEqual(emitted.last, .summary(files: 2, declarations: declarations))
    }
}
