import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaMatch
import FlowDeltaParse
import XCTest

final class SignatureMatchingTests: XCTestCase {
    /// Modeled on `FlowNoiseClassifier.collectSyntax` in 3af3d1d, whose parameter list grew.
    func testSignatureGrowthIsModifiedNotRemovedAdded() throws {
        let old = """
        struct Classifier {
            private static func collectSyntax(
                of node: Node, parent: Node?, rules: Rules, into result: inout Syntax
            ) {
                if rules.comments.contains(node.kind) {
                    return
                }
                if node.children.isEmpty {
                    result.tokens.append(node.text)
                    return
                }
                for child in node.children {
                    collectSyntax(of: child, parent: node, rules: rules, into: &result)
                }
            }
        }
        """
        let new = """
        struct Classifier {
            private static func collectSyntax(
                of node: Node,
                parent: Node?,
                fieldOverride: String? = nil,
                isMemberTerminator: Bool = false,
                options: Options,
                into result: inout Syntax
            ) {
                let rules = options.rules
                if rules.comments.contains(node.kind) {
                    return
                }
                if node.children.isEmpty {
                    result.tokens.append(isMemberTerminator ? ";" : node.text)
                    return
                }
                for child in node.children {
                    collectSyntax(of: child, parent: node, options: options, into: &result)
                }
            }
        }
        """
        let report = try analyze(old: old, new: new)
        let changes = report.entityChanges.filter { ($0.new ?? $0.old)?.name == "collectSyntax" }

        XCTAssertEqual(changes.map(\.kind), [.modified])
        XCTAssertEqual(changes.first?.confidence?.tier, .signature)
        let score = try XCTUnwrap(changes.first?.confidence?.score)
        XCTAssertTrue((0.5 ... 0.95).contains(score), "\(score)")
        let function = try XCTUnwrap(report.functionDeltas.first { $0.entityChange.new?.name == "collectSyntax" })
        XCTAssertNotNil(function.oldGraph)
        XCTAssertNotNil(function.newGraph)
        XCTAssertTrue(function.nodes.contains { $0.state == .retained })
        XCTAssertEqual(report.concerns?.map(\.kind), [.behavioral])
    }

    func testInternalParameterRenameIsModified() throws {
        let old = "struct Scaler {\n    func scale(by factor: Double) -> Double { factor * 2 }\n}\n"
        let new = "struct Scaler {\n    func scale(by multiplier: Double) -> Double { multiplier * 2 }\n}\n"
        let triage = try EntityMatcher().triage(old: entities(old), new: entities(new))
        let change = try XCTUnwrap(triage.changes.first { ($0.new ?? $0.old)?.name == "scale" })

        XCTAssertEqual(change.kind, .modified)
        XCTAssertEqual(change.confidence?.tier, .signature)
        XCTAssertEqual(triage.changes.count, 2)
    }

    /// Modeled on `GitCLIRevisionProvider.init(executableURL:environment:)` in 3af3d1d.
    func testNewOverloadStaysAdded() throws {
        let old = """
        struct Provider {
            init(executableURL: URL) {
                self.executableURL = executableURL
            }
        }
        """
        let new = """
        struct Provider {
            init(executableURL: URL) {
                self.init(executableURL: executableURL, environment: nil)
            }

            init(executableURL: URL, environment: [String: String]?) {
                self.executableURL = executableURL
                self.environment = environment
            }
        }
        """
        let triage = try EntityMatcher().triage(old: entities(old), new: entities(new))
        let initializers = triage.changes.filter { ($0.new ?? $0.old)?.kind == .initializer }

        XCTAssertEqual(initializers.map(\.kind), [.modified, .added])
        XCTAssertEqual(initializers.first?.confidence?.tier, .exactName)
        XCTAssertEqual(
            initializers.last?.new?.qualifiedName,
            "Provider.init(executableURL: URL,environment: [String: String]?)"
        )
        XCTAssertFalse(triage.changes.contains { $0.kind == .removed })
    }

    func testAmbiguousOverloadsUseOptimalAssignment() throws {
        let old = """
        enum Renderer {
            static func render(_ value: Int) -> String {
                let doubled = value * 2
                let total = doubled + value
                return String(total)
            }

            static func render(_ value: String) -> String {
                let trimmed = value.trimmingCharacters(in: .whitespaces)
                return trimmed.uppercased()
            }
        }
        """
        // The overloads swap places, so source position alone would pair them wrongly.
        let new = """
        enum Renderer {
            static func render(_ value: String, style: Style) -> String {
                let trimmed = value.trimmingCharacters(in: .whitespaces)
                return style.apply(trimmed.uppercased())
            }

            static func render(_ value: Int, style: Style) -> String {
                let doubled = value * 2
                let total = doubled + value
                return style.apply(String(total))
            }
        }
        """
        let triage = try EntityMatcher().triage(old: entities(old), new: entities(new))
        let renders = triage.changes.filter { ($0.new ?? $0.old)?.name == "render" }

        XCTAssertEqual(renders.map(\.kind), [.modified, .modified])
        XCTAssertTrue(renders.allSatisfy { $0.confidence?.tier == .signature })
        let pairs = renders.map { ($0.old?.qualifiedName ?? "", $0.new?.qualifiedName ?? "") }
        XCTAssertEqual(pairs.map(\.0), ["Renderer.render(_ value: String)", "Renderer.render(_ value: Int)"])
        XCTAssertEqual(pairs.map(\.1), [
            "Renderer.render(_ value: String,style: Style)",
            "Renderer.render(_ value: Int,style: Style)"
        ])
    }

    func testTrivialBodiesDoNotCrossPairByHash() throws {
        let old = """
        struct Loader {
            func load() {}
        }
        struct Saver {}
        struct Cache {
            func reset() {}
        }
        """
        let new = """
        struct Loader {}
        struct Saver {
            func save() {}
        }
        struct Cache {
            func clear() {}
        }
        """
        let triage = try EntityMatcher().triage(old: entities(old), new: entities(new))
        func change(named name: String) -> EntityChange? {
            triage.changes.first { ($0.new ?? $0.old)?.name == name }
        }

        XCTAssertEqual(change(named: "load")?.kind, .removed)
        XCTAssertEqual(change(named: "save")?.kind, .added)
        // Within one type an empty body still identifies a rename.
        XCTAssertEqual(change(named: "clear")?.kind, .renamed)
        XCTAssertEqual(change(named: "clear")?.confidence?.tier, .structuralHash)
    }

    func testTriageIsPermutationInvariant() throws {
        let oldFiles = [
            ("Sources/Graph.swift", Self.graphOld),
            ("Sources/Render.swift", Self.renderOld)
        ]
        let newFiles = [
            ("Sources/Graph.swift", Self.graphNew),
            ("Sources/Render.swift", Self.renderNew),
            ("Sources/Moved.swift", Self.movedNew)
        ]
        let old = try oldFiles.flatMap { try entities($0.1, path: $0.0) }
        let new = try newFiles.flatMap { try entities($0.1, path: $0.0) }
        let matcher = EntityMatcher()
        let baseline = matcher.triage(old: old, new: new)
        var generator = SplitMix64(seed: 0xF10D_E17A)

        XCTAssertTrue(baseline.changes.contains { $0.confidence?.tier == .signature })
        XCTAssertTrue(baseline.changes.contains { $0.kind == .moved })
        for _ in 0 ..< 24 {
            let shuffled = matcher.triage(old: old.shuffled(using: &generator), new: new.shuffled(using: &generator))
            XCTAssertEqual(shuffled, baseline)
        }
        // Unrelated entities change the size of any hashed collection, and with it any order read from one.
        for count in 1 ... 12 {
            let filler = try entities(
                (0 ..< count).map { "func filler\($0)() { work(\($0)) }" }.joined(separator: "\n"),
                path: "Sources/Filler.swift"
            )
            let padded = matcher.triage(
                old: (old + filler).shuffled(using: &generator),
                new: (new + filler).shuffled(using: &generator)
            )
            XCTAssertEqual(padded.changes.filter { $0.new?.path != "Sources/Filler.swift" }, baseline.changes)
            XCTAssertEqual(padded.matches.filter { $0.new.path != "Sources/Filler.swift" }, baseline.matches)
        }
    }

    func testRenamedOnlyWhenNameOrContainerDiffers() throws {
        let body = "{\n        let total = values.reduce(0, +)\n        return total * scale + offset\n    }"
        let old = try entities("""
        struct Meter {
            func measure(values: [Int], scale: Int, offset: Int) -> Int \(body)
            func average(values: [Int], scale: Int, offset: Int) -> Int \(body.replacingOccurrences(
                of: "total * scale",
                with: "total / scale"
            ))
        }
        struct Gauge {}
        """, path: "Sources/Meter.swift")
            + entities("func tally(values: [Int], scale: Int, offset: Int) -> Int \(body)\n", path: "Sources/A.swift")
        let new = try entities("""
        struct Meter {
            func gauge(values: [Int], scale: Int, offset: Int) -> Int \(body)
        }
        struct Gauge {
            func average(values: [Int], scale: Int, offset: Int) -> Int \(body.replacingOccurrences(
                of: "total * scale",
                with: "total / scale"
            ))
        }
        """, path: "Sources/Meter.swift")
            + entities("func tally(values: [Int], scale: Int) -> Int \(body)\n", path: "Sources/B.swift")
        let triage = EntityMatcher().triage(old: old, new: new)
        func change(named name: String) -> EntityChange? {
            triage.changes.first { $0.new?.name == name }
        }

        XCTAssertEqual(change(named: "gauge")?.kind, .renamed)
        XCTAssertEqual(change(named: "gauge")?.old?.name, "measure")
        XCTAssertEqual(change(named: "average")?.kind, .renamed)
        XCTAssertEqual(
            change(named: "average")?.old?.qualifiedName,
            "Meter.average(values: [Int],scale: Int,offset: Int)"
        )
        XCTAssertEqual(change(named: "tally")?.kind, .moved)
        XCTAssertEqual(change(named: "tally")?.old?.path, "Sources/A.swift")
    }

    func testContainerPathFilledForSwiftTypeScriptPythonGo() throws {
        let swift = try entities("""
        struct Outer {
            struct Inner {
                func run() {}
            }
        }
        extension Outer.Inner {
            func stop() {}
        }
        func free() {}
        """)
        XCTAssertEqual(container(of: "run", in: swift), ["Outer", "Inner"])
        XCTAssertEqual(container(of: "Inner", in: swift), ["Outer"])
        XCTAssertEqual(container(of: "stop", in: swift), ["Outer.Inner"])
        XCTAssertEqual(container(of: "free", in: swift), [])

        let typescript = try entities(
            "class Service {\n  fetch(id: string) { return id; }\n}\nfunction free(a: number) { return a; }\n",
            path: "service.ts",
            language: .typescript
        )
        XCTAssertEqual(container(of: "fetch", in: typescript), ["Service"])
        XCTAssertEqual(container(of: "free", in: typescript), [])

        let python = try entities(
            "class Service:\n    def fetch(self, key):\n        return key\n\ndef free(a):\n    return a\n",
            path: "service.py",
            language: .python
        )
        XCTAssertEqual(container(of: "fetch", in: python), ["Service"])
        XCTAssertEqual(container(of: "free", in: python), [])

        let go = try entities(
            "package fixture\ntype Service struct{}\nfunc (s *Service) Fetch(key string) string { return key }\n"
                + "func Free(a int) int { return a }\n",
            path: "service.go",
            language: .go
        )
        XCTAssertEqual(container(of: "Fetch", in: go), ["Service"])
        XCTAssertEqual(container(of: "Free", in: go), [])

        // Reports made before 0.4 have no container path, so it comes from the qualified name.
        let legacy = try XCTUnwrap(swift.first { $0.name == "run" })
        XCTAssertEqual(withoutContainerPath(legacy).resolvedContainerPath, ["Outer", "Inner"])
        let legacyGo = try XCTUnwrap(go.first { $0.name == "Fetch" })
        XCTAssertEqual(withoutContainerPath(legacyGo).resolvedContainerPath, ["Service"])
    }

    // MARK: Helpers

    private func container(of name: String, in entities: [SourceEntity]) -> [String]? {
        entities.first { $0.name == name }?.containerPath
    }

    private func withoutContainerPath(_ entity: SourceEntity) -> SourceEntity {
        SourceEntity(
            id: entity.id,
            kind: entity.kind,
            name: entity.name,
            qualifiedName: entity.qualifiedName,
            path: entity.path,
            range: entity.range,
            body: entity.body,
            parameterNames: entity.parameterNames,
            resultNames: entity.resultNames,
            declarationHeader: entity.declarationHeader
        )
    }

    private func entities(
        _ source: String,
        path: String = "Fixture.swift",
        language: SourceLanguage = .swift
    ) throws -> [SourceEntity] {
        let snapshot = SourceSnapshot(path: path, revision: RevisionIdentity("r"), language: language, text: source)
        let tree = try SourceSyntaxParser().parse(snapshot)
        return SourceEntityExtractor().entities(in: tree)
    }

    private func analyze(old: String, new: String, path: String = "Classifier.swift") throws
        -> RevisionFlowDeltaReport
    {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(base: base, target: target, files: [FileComparison(
            old: SourceSnapshot(path: path, revision: base, language: .swift, text: old),
            new: SourceSnapshot(path: path, revision: target, language: .swift, text: new)
        )]))
    }
}

/// A small seeded generator, so shuffles repeat across runs and platforms.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

private extension SignatureMatchingTests {
    static let graphOld = """
    struct Graph {
        func choose(_ id: Int) {
            selected = id
            delegate?.didSelect(id)
            updateEmphasis()
        }

        func steps(for function: Function, disambiguate: Bool) -> [Step] {
            let nodes = function.nodes.filter { $0.isChanged }
            return nodes.map { Step(node: $0, prefix: disambiguate ? function.name : "") }
        }

        func steps(for function: Function) -> [Step] {
            steps(for: function, disambiguate: false)
        }
    }

    extension Graph {
        func reset() {}
    }

    extension Graph {
        func clear() {}
    }
    """

    static let graphNew = """
    struct Graph {
        func choose(_ id: Int, takeFocus: Bool = false) {
            selected = id
            delegate?.didSelect(id)
            if takeFocus {
                window?.makeFirstResponder(self)
            }
            updateEmphasis()
        }

        func steps(for function: Function, disambiguate: Bool, policy: Policy) -> [Step] {
            let nodes = function.nodes.filter { $0.isChanged && !policy.hides($0) }
            return nodes.map { Step(node: $0, prefix: disambiguate ? function.name : "") }
        }

        func steps(for function: Function) -> [Step] {
            steps(for: function, disambiguate: false, policy: .showAll)
        }
    }

    extension Graph {
        func reset() {}
    }

    extension Graph {
        func clear() {}
    }

    extension Graph {
        func flush() {}
    }
    """

    static let renderOld = """
    enum Renderer {
        static func render(_ value: Int) -> String {
            let doubled = value * 2
            let total = doubled + value
            return String(total)
        }

        static func render(_ value: String) -> String {
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            return trimmed.uppercased()
        }

        static func describe(_ items: [String], separator: String, terminator: String) -> String {
            let joined = items.joined(separator: separator)
            return joined + terminator + String(items.count)
        }
    }
    """

    static let renderNew = """
    enum Renderer {
        static func render(_ value: String, style: Style) -> String {
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            return style.apply(trimmed.uppercased())
        }

        static func render(_ value: Int, style: Style) -> String {
            let doubled = value * 2
            let total = doubled + value
            return style.apply(String(total))
        }
    }
    """

    static let movedNew = """
    enum Renderer {
        static func describe(_ items: [String], separator: String, terminator: String) -> String {
            let joined = items.joined(separator: separator)
            return joined + terminator + String(items.count)
        }
    }
    """
}
