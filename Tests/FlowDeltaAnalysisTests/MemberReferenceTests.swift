@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import FlowDeltaParse
import XCTest

final class MemberReferenceTests: XCTestCase {
    private typealias Source = MemberSource

    /// A type that adds a member, and an entity in another file whose new body reads it through a receiver that does
    /// not name the type.
    private static let addedMemberFixtures: [(definer: String, user: String, sources: [Source])] = [
        ("SyntaxNode", "lowerSwitch", [
            (
                "Profile.swift", .swift,
                "extension SyntaxNode {\n    var flowCaseHeader: String { text }\n}\n",
                """
                extension SyntaxNode {
                    var flowCaseHeader: String { text }
                    var flowCaseSourceHeader: String { text + ":" }
                }

                """
            ),
            (
                "Builder.swift", .swift,
                "struct Builder {\n    func lowerSwitch(branch: SyntaxNode) -> String {\n"
                    + "        return label(branch)\n    }\n}\n",
                """
                struct Builder {
                    func lowerSwitch(branch: SyntaxNode) -> String {
                        return compact(branch.flowCaseSourceHeader)
                    }
                }

                """
            )
        ]),
        ("Shape", "area", [
            ("shape.ts", .typescript, "class Shape { width = 1; }\n", "class Shape { width = 1; height = 2; }\n"),
            (
                "area.ts", .typescript,
                "import { Shape } from './shape';\n\nfunction area(shape) { return shape.width; }\n",
                "import { Shape } from './shape';\n\nfunction area(shape) { return shape.width * shape.height; }\n"
            )
        ]),
        ("Shape", "area", [
            ("shape.js", .javascript, "class Shape { width = 1; }\n", "class Shape { width = 1; height = 2; }\n"),
            (
                "area.js", .javascript,
                "import { Shape } from './shape';\n\nfunction area(shape) { return shape.width; }\n",
                "import { Shape } from './shape';\n\nfunction area(shape) { return shape.width * shape.height; }\n"
            )
        ]),
        ("Shape", "area", [
            ("shape.py", .python, "class Shape:\n    width = 1\n", "class Shape:\n    width = 1\n    height = 2\n"),
            (
                "area.py", .python,
                "from shape import Shape\n\n\ndef area(shape):\n    return shape.width\n",
                "from shape import Shape\n\n\ndef area(shape):\n    return shape.width * shape.height\n"
            )
        ]),
        ("__init__", "check", [
            (
                "store.py", .python,
                "class Store:\n    def __init__(self):\n        self.items = []\n",
                "class Store:\n    def __init__(self):\n        self.items = []\n        self.limit = 3\n"
            ),
            (
                "check.py", .python,
                "from store import Store\n\n\ndef check(store):\n    return len(store.items)\n",
                "from store import Store\n\n\ndef check(store):\n    return len(store.items) < store.limit\n"
            )
        ]),
        ("Shape", "area", [
            (
                "shape.go", .go,
                "package p\n\ntype Shape struct {\n\tWidth int\n}\n",
                "package p\n\ntype Shape struct {\n\tWidth  int\n\tHeight int\n}\n"
            ),
            (
                "area.go", .go,
                "package p\n\nfunc area(s Shape) int {\n\treturn s.Width\n}\n",
                "package p\n\nfunc area(s Shape) int {\n\treturn s.Width * s.Height\n}\n"
            )
        ])
    ]

    func testAMemberAddedInOneEntityAndUsedInAnotherLinksThemAcrossLanguages() throws {
        for fixture in Self.addedMemberFixtures {
            let label = fixture.sources[0].path
            let report = try analyzeMembers(fixture.sources)
            let user = try changedEntityID(fixture.user, in: report)
            let definer = try changedEntityID(fixture.definer, in: report)
            XCTAssertEqual(
                MemberReferences.references(in: report.files).map { [$0.user, $0.definer] },
                [[user, definer]],
                label
            )
            let concerns = try XCTUnwrap(report.concerns, label)
            XCTAssertEqual(concerns.map(\.kind), [.behavioral], label)
            XCTAssertFalse(report.isTangled, label)
            XCTAssertTrue(
                concerns[0].links.contains(FlowConcernLink(
                    from: user, to: definer, reason: .reference, isMemberReference: true
                )),
                "\(label): \(concerns[0].links)"
            )
        }
    }

    func testACommonNameThatWasNotChangedDoesNotLink() throws {
        // `Cart` changes, but not its `count`, so a new `items.count` is not about `Cart`.
        let unchanged = try analyzeMembers([
            (
                "Cart.swift", .swift,
                "struct Cart {\n    var count = 0\n    var label = \"a\"\n}\n",
                "struct Cart {\n    var count = 0\n    var label = \"b\"\n}\n"
            ),
            (
                "Summary.swift", .swift,
                "func summary(items: [Int]) -> Int {\n    return 1\n}\n",
                "func summary(items: [Int]) -> Int {\n    return items.count\n}\n"
            )
        ])
        XCTAssertEqual(MemberReferences.references(in: unchanged.files), [])
        XCTAssertEqual(unchanged.concerns?.map(\.kind), [.behavioral, .behavioral])
        XCTAssertTrue(unchanged.isTangled)

        // `Cart` adds `count`, but a common name read from another receiver could be any collection's.
        let common = try analyzeMembers([
            (
                "Cart.swift", .swift,
                "struct Cart {\n    var label = \"a\"\n}\n",
                "struct Cart {\n    var label = \"a\"\n    var count = 0\n}\n"
            ),
            (
                "Summary.swift", .swift,
                "func summary(items: [Int]) -> Int {\n    return 1\n}\n",
                "func summary(items: [Int]) -> Int {\n    return items.count\n}\n"
            )
        ])
        XCTAssertEqual(MemberReferences.references(in: common.files), [])
        XCTAssertTrue(common.isTangled)
    }

    func testAMemberThatSeveralChangesDefineLinksOnlyThroughItsContainer() throws {
        let sources: [Source] = [
            (
                "Types.swift", .swift,
                "struct Badge {\n    var size = 1\n}\nstruct Banner {\n    var size = 1\n}\n",
                "struct Badge {\n    var size = 1\n    static var caption = \"b\"\n}\n"
                    + "struct Banner {\n    var size = 1\n    static var caption = \"c\"\n}\n"
            ),
            (
                "Show.swift", .swift,
                "func show(item: Item) -> Int {\n    return 1\n}\nfunc tag() -> Int {\n    return 1\n}\n",
                "func show(item: Item) -> String {\n    return item.caption\n}\n"
                    + "func tag() -> String {\n    return Banner.caption\n}\n"
            )
        ]
        let report = try analyzeMembers(sources)
        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            try [MemberReference(
                user: changedEntityID("tag", in: report),
                definer: changedEntityID("Banner", in: report),
                member: "caption"
            )],
            "`item.caption` could be either type's; `Banner.caption` names its type"
        )
    }

    func testASwiftImplicitMemberLinksOnlyToACaseOrPropertyOfAType() throws {
        // A local function is not a member, so `r.pythonize(1)` is not about `Checks`.
        let local = try analyzeMembers([
            (
                "Checks.swift", .swift,
                "final class Checks {\n    func testA() {\n        use(1)\n    }\n}\n",
                "final class Checks {\n    func testA() {\n        func pythonize(_ v: Int) -> Int { v }\n"
                    + "        use(pythonize(1))\n    }\n}\n"
            ),
            (
                "Run.swift", .swift,
                "func run(r: Runner) -> Int {\n    return 1\n}\n",
                "func run(r: Runner) -> Int {\n    return r.pythonize(1)\n}\n"
            )
        ])
        XCTAssertEqual(MemberReferences.references(in: local.files), [])
        XCTAssertTrue(local.isTangled)

        // An implicit `.swift` names a case or property, not a method.
        let methods = try analyzeMembers([
            (
                "Checks.swift", .swift,
                "final class Checks {\n    func testA() {\n        use(1)\n    }\n}\n",
                "final class Checks {\n    func testA() {\n        use(1)\n    }\n"
                    + "    func swift() -> Int {\n        return 1\n    }\n}\n"
            ),
            (
                "Run.swift", .swift,
                "func run() -> Int {\n    return 1\n}\n",
                "func run() -> Int {\n    load(.swift)\n    return 1\n}\n"
            )
        ])
        XCTAssertEqual(MemberReferences.references(in: methods.files), [])
        XCTAssertTrue(methods.isTangled)

        // A new enum's cases may mirror another enum's, such as `SourceLanguage`'s.
        let mirrored = try analyzeMembers([
            ("Family.swift", .swift, "", "enum Family {\n    case swift\n    case python\n}\n"),
            (
                "Run.swift", .swift,
                "func run(language: Language) -> Int {\n    return 1\n}\n",
                "func run(language: Language) -> Int {\n    load(.python)\n    switch language {\n"
                    + "    case .swift: return 2\n    default: return 1\n    }\n}\n"
            )
        ])
        XCTAssertEqual(MemberReferences.references(in: mirrored.files), [])

        let cases = try analyzeMembers([
            (
                "Language.swift", .swift,
                "enum Language {\n    case swift\n}\n",
                "enum Language {\n    case swift\n    case python\n}\n"
            ),
            (
                "Run.swift", .swift,
                "func run() -> Int {\n    return 1\n}\n",
                "func run() -> Int {\n    load(.python)\n    return 1\n}\n"
            )
        ])
        XCTAssertEqual(
            MemberReferences.references(in: cases.files),
            try [MemberReference(
                user: changedEntityID("run", in: cases),
                definer: changedEntityID("Language", in: cases),
                member: "python"
            )]
        )
        XCTAssertFalse(cases.isTangled)
    }

    func testAnExistingUseOfAChangedMemberDoesNotLink() throws {
        let report = try analyzeMembers([
            (
                "Profile.swift", .swift,
                "extension SyntaxNode {\n    var header: String { text }\n}\n",
                "extension SyntaxNode {\n    var header: String { text + \":\" }\n}\n"
            ),
            (
                "Render.swift", .swift,
                "func render(branch: Item) -> Int {\n    use(branch.header)\n    return 1\n}\n",
                "func render(branch: Item) -> Int {\n    use(branch.header)\n    return 2\n}\n"
            )
        ])
        XCTAssertEqual(MemberReferences.references(in: report.files), [])
        XCTAssertTrue(report.isTangled)

        // A computed property whose body alone changed builds without that change, but a receiver named after its
        // type makes the two one concern.
        let bodyOnly = try analyzeMembers([
            (
                "Profile.swift", .swift,
                "extension SyntaxNode {\n    var header: String { text }\n}\n",
                "extension SyntaxNode {\n    var header: String { text + \":\" }\n}\n"
            ),
            (
                "Render.swift", .swift,
                "func render(syntaxNode: SyntaxNode) -> Int {\n    return 1\n}\n",
                "func render(syntaxNode: SyntaxNode) -> Int {\n    use(syntaxNode.header)\n    return 1\n}\n"
            )
        ])
        XCTAssertEqual(
            MemberReferences.references(in: bodyOnly.files),
            try [MemberReference(
                user: changedEntityID("render", in: bodyOnly),
                definer: changedEntityID("SyntaxNode", in: bodyOnly),
                member: "header",
                isBodyOnly: true
            )]
        )
        XCTAssertFalse(bodyOnly.isTangled)
        XCTAssertEqual(FlowStackPlanner.plan(bodyOnly.with(concerns: nil)).edges, [])

        let newUse = try analyzeMembers([
            (
                "Profile.swift", .swift,
                "extension SyntaxNode {\n    var header: String { text }\n}\n",
                "extension SyntaxNode {\n    var header: Substring { text[...] }\n}\n"
            ),
            (
                "Render.swift", .swift,
                "func render(syntaxNode: SyntaxNode) -> Int {\n    return 1\n}\n",
                "func render(syntaxNode: SyntaxNode) -> Int {\n    use(syntaxNode.header)\n    return 1\n}\n"
            )
        ])
        XCTAssertEqual(
            MemberReferences.references(in: newUse.files),
            try [MemberReference(
                user: changedEntityID("render", in: newUse),
                definer: changedEntityID("SyntaxNode", in: newUse),
                member: "header"
            )],
            "A new use of a member whose type changed links through a receiver named after the type"
        )
        XCTAssertFalse(newUse.isTangled)
    }

    func testTheStackPlanLandsAMemberDefinitionBeforeItsUse() throws {
        let sources = Self.addedMemberFixtures[0].sources
        // Without concerns, each file is its own slice, and the user's file comes first by path.
        let report = try analyzeMembers(sources).with(concerns: nil)
        let user = try changedEntityID("lowerSwitch", in: report)
        let definer = try changedEntityID("SyntaxNode", in: report)

        let plan = FlowStackPlanner.plan(report)

        let order = plan.slices.map { $0.members.map(\.qualifiedName) }
        XCTAssertEqual(order.first, ["SyntaxNode"], order.description)
        XCTAssertEqual(plan.slices.count, 2)
        let edge = try XCTUnwrap(plan.edges.first)
        XCTAssertEqual(plan.edges.count, 1)
        XCTAssertEqual(edge.strength, .required)
        XCTAssertTrue(edge.isHonored)
        XCTAssertEqual(edge.earlier, plan.slices[0].id)
        XCTAssertEqual(
            edge.dependencies,
            [FlowStackDependency(prerequisite: definer, dependent: user, reason: .member)]
        )

        // With the grouper's concerns, the two changes are one slice.
        let grouped = try FlowStackPlanner.plan(analyzeMembers(sources))
        XCTAssertEqual(grouped.slices.count, 1)
        XCTAssertEqual(Set(grouped.slices[0].members.map(\.id)).isSuperset(of: [user, definer]), true)
    }

    func testMemberReferencesAreDeterministic() throws {
        var sources: [Source] = []
        for (index, fixture) in Self.addedMemberFixtures.enumerated() {
            sources += fixture.sources.map { ("\(index)/\($0.path)", $0.language, $0.old, $0.new) }
        }
        let report = try analyzeMembers(sources)
        let references = MemberReferences.references(in: report.files)
        // The TypeScript and JavaScript users each read `shape.height` of a `Shape` that two files declare, and each
        // links to the one it imports.
        XCTAssertEqual(references.count, Self.addedMemberFixtures.count)
        XCTAssertEqual(references, references.sorted())
        XCTAssertEqual(MemberReferences.references(in: report.files.reversed()), references)
        let again = try analyzeMembers(sources.reversed())
        XCTAssertEqual(MemberReferences.references(in: again.files), references)
        XCTAssertEqual(Set(again.concerns ?? []), Set(report.concerns ?? []))
        XCTAssertEqual(HeuristicConcernGrouper().concerns(for: report), report.concerns)
        XCTAssertEqual(FlowStackPlanner.plan(report), FlowStackPlanner.plan(report))
    }
}
