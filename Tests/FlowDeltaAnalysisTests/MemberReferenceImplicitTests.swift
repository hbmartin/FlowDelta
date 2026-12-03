@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Swift members read through implicit `self`, and the names a body binds, which are never such reads.
final class MemberReferenceImplicitTests: XCTestCase {
    func testASwiftBodyBindsEveryPatternParameterAndLocalDeclaration() throws {
        let source = """
        struct Panel {
            func draw(scale s: Int) -> Int {
                let (a, b) = (1, 2)
                if let width { print(width) }
                guard let z = maybe else { return 0 }
                for item in items { _ = item }
                let f = { (x: Int) in x + $0 }
                let g = { [weak self, w = width] y in y }
                do { try run() } catch { print(error) }
                switch value { case .some(let v): break; case let .pair(p, q): break; default: break }
                if case let .some(r) = opt {}
                while let n = next() {}
                func helper(k: Int) {}
                outer: for _ in 0..<1 { break outer }
                return foo(width: width, s) + (h: height).h + Canvas().x
            }
        }

        """
        let draw = try entity("draw", in: [("a.swift", .swift, "", source)])

        let bound = MemberImplicitReads.boundNames(of: draw, language: .swift)

        let expected: Set = [
            "scale", "s", "a", "b", "width", "z", "item", "f", "x", "$0", "g", "w", "y", "error", "v", "p", "q", "r",
            "n", "helper", "k", "newValue", "oldValue"
        ]
        XCTAssertEqual(expected.subtracting(bound), [])
        let reads: Set = [
            "draw", "print", "maybe", "items", "run", "value", "some", "pair", "opt", "next", "outer", "foo", "height",
            "h", "Canvas"
        ]
        XCTAssertEqual(reads.intersection(bound), [])
    }

    func testInitializerAndSubscriptParametersAreBound() throws {
        let source = """
        struct Panel {
            init(width: Int) { self.width = width }
            subscript(index: Int) -> Int { get { index } set { store = newValue } }
        }

        """
        let sources: [MemberSource] = [("a.swift", .swift, "", source)]

        XCTAssertTrue(try MemberImplicitReads.boundNames(of: entity("init", in: sources), language: .swift)
            .contains("width"))
        let subscriptNames = try MemberImplicitReads.boundNames(of: entity("subscript", in: sources), language: .swift)
        XCTAssertTrue(subscriptNames.isSuperset(of: ["index", "newValue"]))
        XCTAssertFalse(subscriptNames.contains("store"))
    }

    func testAccessorParametersBindAndModifiersReadNothing() throws {
        // `set(value)`, `willSet(next)` and `didSet(old)` name their parameter without a field, and inside a body
        // `nonisolated(unsafe)` parses as a call.
        let source = """
        struct Box {
            var store: [Int] = []
            subscript(i: Int) -> Int {
                get { store[i] }
                set(value) { store[i] = value }
            }
            func update() {
                var local = 0 {
                    willSet(next) { print(next) }
                    didSet(old) { print(old) }
                }
                nonisolated(unsafe) var shared = 1
                local = shared
            }
        }

        """
        let sources: [MemberSource] = [("a.swift", .swift, "", source)]
        let subscriptEntity = try entity("subscript", in: sources)
        let update = try entity("update", in: sources)

        XCTAssertTrue(MemberImplicitReads.boundNames(of: subscriptEntity, language: .swift).contains("value"))
        XCTAssertTrue(MemberImplicitReads.boundNames(of: update, language: .swift).isSuperset(of: ["next", "old"]))
        XCTAssertEqual(MemberImplicitReads.reads(of: subscriptEntity), ["store", "store"])
        XCTAssertEqual(MemberImplicitReads.reads(of: update), ["print", "print"])

        // So a type that adds members of those names links to neither.
        let old = source.replacingOccurrences(
            of: "set(value) { store[i] = value }",
            with: "set { store[i] = newValue }"
        )
        .replacingOccurrences(of: "next", with: "newValue").replacingOccurrences(of: "old", with: "oldValue")
        let members = "var value = 0\n    var next = 0\n    var old = 0\n    var store"
        let new = source.replacingOccurrences(of: "var store", with: members)
        let report = try analyzeMembers([("Box.swift", .swift, old, new)])
        XCTAssertEqual(MemberReferences.references(in: report.files), [])
    }

    func testOtherLanguagesBindOnlyTheirHeaderAndParameters() throws {
        let sources: [MemberSource] = [
            (
                "a.ts",
                .typescript,
                "",
                "function total(items, scale) {\n  const sum = items.length;\n  return sum;\n}\n"
            ),
            ("b.py", .python, "", "def total(items, scale):\n    sum = len(items)\n    return sum\n"),
            (
                "c.go",
                .go,
                "",
                "package p\n\nfunc Total(items []int, scale int) int {\n\tsum := len(items)\n\treturn sum\n}\n"
            )
        ]
        for (source, name) in zip(sources, ["total", "total", "Total"]) {
            let bound = try MemberImplicitReads.boundNames(of: entity(name, in: [source]), language: source.language)
            XCTAssertTrue(bound.isSuperset(of: ["items", "scale"]), source.path)
            XCTAssertFalse(bound.contains("sum"), source.path)
        }
    }

    // MARK: Implicit self

    func testANewBareReadOfAnAddedOrChangedMemberLinks() throws {
        let cases: [(member: String, old: String, new: String, read: String)] = [
            ("width", "", "    var width = 2\n", "height + width"),
            ("width", "    var width: Int = 2\n", "    var width: Double = 2\n", "height + Int(width)"),
            ("layout", "", "    func layout() -> Int { 1 }\n", "height + layout()")
        ]
        for (member, old, new, read) in cases {
            let report = try analyzeMembers(panel(members: (old, new), oldDraw: "height", newDraw: read))
            let definer = member == "layout" ? "layout" : "Panel"
            XCTAssertEqual(
                MemberReferences.references(in: report.files),
                try [MemberReference(
                    user: changedEntityID("draw", in: report),
                    definer: changedEntityID(definer, in: report),
                    member: member
                )],
                read
            )
        }
    }

    func testABoundNameThatShadowsTheMemberDoesNotLink() throws {
        let draws = [
            "{ let width = 3; return height + width }()",
            "[1].map { width in width + height }.count",
            "{ if let width = Optional(3) { return width }; return height }()",
            "{ for width in [1] { return width }; return height }()",
            "{ () -> Int in func width() -> Int { 1 }; return width() }()"
        ]
        for draw in draws {
            let report = try analyzeMembers(panel(
                members: ("", "    var width = 2\n"),
                oldDraw: "height",
                newDraw: draw
            ))
            XCTAssertEqual(MemberReferences.references(in: report.files), [], draw)
        }

        // An initializer's parameter is bound by its header.
        let initializer = try analyzeMembers([(
            "Panel.swift", .swift,
            "struct Panel {\n    var height = 1\n    init(width: Int) {\n        height = 1\n    }\n}\n",
            "struct Panel {\n    var height = 1\n    var width = 2\n    init(width: Int) {\n        height = width\n"
                + "    }\n}\n"
        )])
        XCTAssertEqual(MemberReferences.references(in: initializer.files), [])
    }

    func testALocalDictionaryDoesNotLinkToATestHelperOfTheSameName() throws {
        // `99b2584`: a local `groups` dictionary in a `FlowGraphView` method, and a test helper `groups(of:)`. The
        // helper here also extends `FlowGraphView`, so the bare `groups` would read its own type's member if the
        // local binding did not hide it.
        let report = try analyzeMembers([
            (
                "Sources/FlowDeltaUI/FlowGraphView+Accessibility.swift", .swift,
                "extension FlowGraphView {\n"
                    + "    func setAccessibilityRegions(_ regions: [FlowGraphAccessibilityRegion]) {\n"
                    + "        accessibilityModel.regions = regions\n    }\n}\n",
                "extension FlowGraphView {\n"
                    + "    func setAccessibilityRegions(_ regions: [FlowGraphAccessibilityRegion]) {\n"
                    + "        var groups: [StableID: FlowGraphRegionGroup] = [:]\n"
                    + "        for region in regions {\n"
                    + "            let model = accessibilityModel\n"
                    + "            let group = model.groups[region.id] ?? model.previousGroups[region.id]\n"
                    + "                ?? FlowGraphRegionGroup(regionID: region.id, graph: self)\n"
                    + "            group.setAccessibilityLabel(region.label)\n"
                    + "            groups[region.id] = group\n"
                    + "        }\n"
                    + "        accessibilityModel.regions = regions\n"
                    + "        accessibilityModel.previousGroups = accessibilityModel.groups.filter {\n"
                    + "            groups[$0.key] == nil\n"
                    + "        }\n"
                    + "        accessibilityModel.groups = groups\n"
                    + "    }\n}\n"
            ),
            (
                "Tests/FlowDeltaUITests/GraphAccessibilityTestSupport.swift", .swift,
                "enum GraphAccessibilityReview {}\n",
                "enum GraphAccessibilityReview {\n    static func groups(of view: FlowGraphView) -> [Int] {\n"
                    + "        []\n    }\n}\n\nextension FlowGraphView {\n    func groups(of kind: Int) -> [Int] {\n"
                    + "        []\n    }\n}\n"
            )
        ])

        XCTAssertEqual(MemberReferences.references(in: report.files), [])
    }

    func testRewritingSelfDotAMemberAsTheBareMemberIsNotAChange() throws {
        let report = try analyzeMembers(panel(
            members: ("    var width: Int = 2\n", "    var width: Double = 2\n"),
            oldDraw: "height + self.width",
            newDraw: "height + width"
        ))

        XCTAssertEqual(MemberRevision(files: report.files).uses.filter { $0.member == "width" }.map(\.isGone), [])
        XCTAssertEqual(MemberReferences.references(in: report.files), [])
    }

    func testMovingABareReadToAnotherTypeStartsAndStopsReads() throws {
        // `10287d7`: the tests' own `detailedReport()` moves to `SummaryFixture`, so a bare call becomes a qualified
        // one. The test reads the member as often as before, but through another type.
        let report = try analyzeMembers([
            (
                "Tests/KitTests/SummaryTests.swift", .swift,
                "final class SummaryTests {\n    func testRun() {\n        _ = detailedReport()\n    }\n\n"
                    + "    private func detailedReport() -> Int {\n        1\n    }\n}\n",
                "final class SummaryTests {\n    func testRun() {\n        _ = SummaryFixture.detailedReport()\n"
                    + "    }\n}\n"
            ),
            (
                "Tests/KitTests/SummaryFixture.swift", .swift,
                "",
                "enum SummaryFixture {\n    static func detailedReport() -> Int {\n        1\n    }\n}\n"
            )
        ])
        let testRun = try changedEntityID("testRun", in: report)

        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            try [
                MemberReference(
                    user: testRun,
                    definer: changedEntityID("detailedReport", in: "SummaryFixture", of: report),
                    member: "detailedReport"
                ),
                MemberReference(
                    user: testRun,
                    definer: changedEntityID("detailedReport", in: "SummaryTests", of: report),
                    member: "detailedReport",
                    isRemoval: true
                )
            ].sorted()
        )
    }

    func testABodyOnlyChangeToAnImplicitlyReadMemberGroupsButOrdersNothing() throws {
        let report = try analyzeMembers(panel(
            members: ("    var width = 2\n", "    var width = 3\n"),
            oldDraw: "height",
            newDraw: "height + width"
        ))

        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            try [MemberReference(
                user: changedEntityID("draw", in: report),
                definer: changedEntityID("Panel", in: report),
                member: "width",
                isBodyOnly: true
            )]
        )
        XCTAssertEqual(report.concerns?.count, 1)
        let plan = FlowStackPlanner.plan(report.with(concerns: nil))
        XCTAssertEqual(plan.edges.filter { $0.strength == .required }, [])
        XCTAssertFalse(plan.edges.flatMap(\.dependencies).contains { $0.reason == .member })
    }

    func testImplicitReadsAreLinearInTheBody() throws {
        /// One side of a `draw` method whose `lines` lines each read `read`.
        func side(_ read: String, lines: Int, revision: String) throws -> (SourceSnapshot, SourceEntity) {
            let statements = (1 ... lines).map { "        let v\($0) = \(read) + v\($0 - 1)\n" }.joined()
            let text = "struct Panel {\n    var width = 1\n    func draw() -> Int {\n        let v0 = 0\n" + statements
                + "        return v\(lines)\n    }\n}\n"
            let snapshot = SourceSnapshot(
                path: "a.swift",
                revision: RevisionIdentity(revision),
                language: .swift,
                text: text
            )
            let analysis = try SourceAnalyzer().parse(snapshot, limits: AnalysisLimits())
            return try (snapshot, XCTUnwrap(analysis.entities.first { $0.name == "draw" }))
        }
        /// A revision in which `draw` starts reading `width` on each of its lines.
        func revision(lines: Int) throws -> FileFlowDelta {
            let (oldSnapshot, old) = try side("1", lines: lines, revision: "base")
            let (newSnapshot, new) = try side("width", lines: lines, revision: "target")
            return FileFlowDelta(
                comparison: FileComparison(old: oldSnapshot, new: newSnapshot),
                entityChanges: [EntityChange(kind: .modified, old: old, new: new, confidence: nil)],
                functionDeltas: []
            )
        }
        let file = try revision(lines: 100)
        let uses = MemberRevision(files: [file]).uses
        XCTAssertEqual(try MemberImplicitReads.reads(of: XCTUnwrap(file.entityChanges.first?.new)).count, 100)
        XCTAssertEqual(uses.map(\.member), ["width"])
        XCTAssertEqual(uses.first?.receivers, [.type("Panel")])

        let ratio = try growth(from: 1500) { lines in
            let file = try revision(lines: lines)
            return { _ = MemberRevision(files: [file]).uses }
        }
        // About 4 in a debug build; counting each receiver's reads by rescanning them made it about 15.
        XCTAssertLessThan(ratio, 8, "member uses of a body four times as long took \(ratio) times as long")
    }

    // MARK: Support

    /// A `Panel` whose own body changes from `members.old` to `members.new`, and whose `draw` returns `oldDraw`, then
    /// `newDraw`, in a file of its own.
    private func panel(members: (old: String, new: String), oldDraw: String, newDraw: String) -> [MemberSource] {
        let draw = { (value: String) in "    func draw() -> Int {\n        return \(value)\n    }\n" }
        return [(
            "Panel.swift", .swift,
            "struct Panel {\n    var height = 1\n\(members.old)\(draw(oldDraw))}\n",
            "struct Panel {\n    var height = 1\n\(members.new)\(draw(newDraw))}\n"
        )]
    }

    /// The target side's entity with the name, in fixture files analyzed as added.
    private func entity(_ name: String, in sources: [MemberSource]) throws -> SourceEntity {
        let report = try analyzeMembers(sources)
        return try XCTUnwrap(report.entityChanges.lazy.compactMap(\.new).first { $0.name == name }, name)
    }
}
