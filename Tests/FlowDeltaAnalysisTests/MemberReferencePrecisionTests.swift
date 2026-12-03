@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Reads that are not about the type that changed, and the links that must stay.
final class MemberReferencePrecisionTests: XCTestCase {
    func testAReadThroughSelfOrThisLinksOnlyToTheReadersOwnType() throws {
        // Only another type adds a `width`, `timeout` or `options`; the reader reads its own.
        let others: [[MemberSource]] = [
            [
                (
                    "a.swift", .swift,
                    "struct Panel {\n    var width = 1\n    func draw() -> Int {\n        return 1\n    }\n}\n",
                    "struct Panel {\n    var width = 1\n    func draw() -> Int {\n        return self.width\n    }\n}\n"
                ),
                (
                    "b.swift",
                    .swift,
                    "struct Frame {\n    var height = 1\n}\n",
                    "struct Frame {\n    var height = 1\n    var width = 3\n}\n"
                )
            ],
            [
                (
                    "a.py", .python,
                    "class A:\n    def __init__(self):\n        self.timeout = 1\n\n    def wait(self):\n"
                        + "        return 0\n",
                    "class A:\n    def __init__(self):\n        self.timeout = 1\n\n    def wait(self):\n"
                        + "        return self.timeout\n"
                ),
                ("b.py", .python, "class B:\n    retries = 1\n", "class B:\n    retries = 1\n    timeout = 5\n")
            ],
            [
                (
                    "a.ts", .typescript,
                    "export class Client {\n  options = {};\n  send() {\n    return 1;\n  }\n}\n",
                    "export class Client {\n  options = {};\n  send() {\n    return this.options;\n  }\n}\n"
                ),
                (
                    "b.ts", .typescript,
                    "export class Server {\n  port = 1;\n}\n",
                    "export class Server {\n  port = 1;\n  options = { verbose: true };\n}\n"
                )
            ]
        ]
        for sources in others {
            let report = try analyzeMembers(sources)
            XCTAssertEqual(MemberReferences.references(in: report.files), [], sources[0].path)
        }

        let own = try analyzeMembers([(
            "a.swift", .swift,
            "struct Panel {\n    var width = 1\n    func draw() -> Int {\n        return 1\n    }\n}\n",
            "struct Panel {\n    var width = 1\n    var depth = 2\n    func draw() -> Int {\n"
                + "        return self.depth\n    }\n}\n"
        )])
        XCTAssertEqual(
            MemberReferences.references(in: own.files),
            try [MemberReference(
                user: changedEntityID("draw", in: own),
                definer: changedEntityID("Panel", in: own),
                member: "depth"
            )]
        )
    }

    func testOnlyTheReceiversOfTheNewReadsCount() throws {
        // `self.depth` was read before; only the new `frame.depth` is a new use.
        let report = try analyzeMembers([
            (
                "Frame.swift", .swift,
                "struct Frame {\n    var depth: Int = 1\n}\n",
                "struct Frame {\n    var depth: Double = 1\n}\n"
            ),
            (
                "Panel.swift", .swift,
                "struct Panel {\n    var depth: Int = 1\n    func draw(frame: Frame) -> Int {\n"
                    + "        return self.depth\n    }\n}\n",
                "struct Panel {\n    var depth: Double = 1\n    func draw(frame: Frame) -> Int {\n"
                    + "        return self.depth + frame.depth\n    }\n}\n"
            )
        ])
        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            try [MemberReference(
                user: changedEntityID("draw", in: report),
                definer: changedEntityID("Frame", in: report),
                member: "depth"
            )]
        )
    }

    func testASwiftTypeAliasNamesTheTypeItAliases() throws {
        func sources(alias: String) -> [MemberSource] {
            [
                (
                    "Support.swift", .swift,
                    "enum GraphReview {\n    static func blank() -> Int { 0 }\n}\n",
                    "enum GraphReview {\n    static func blank() -> Int { 0 }\n"
                        + "    static func shipping() -> Int { 1 }\n}\n"
                ),
                (
                    "Tests.swift", .swift,
                    "final class GraphTests {\n    private typealias Review = \(alias)\n    func testA() {\n"
                        + "        use(Review.blank())\n    }\n}\n",
                    "final class GraphTests {\n    private typealias Review = \(alias)\n    func testA() {\n"
                        + "        use(Review.shipping())\n    }\n}\n"
                )
            ]
        }
        let aliased = try analyzeMembers(sources(alias: "GraphReview"))
        XCTAssertEqual(
            MemberReferences.references(in: aliased.files),
            try [MemberReference(
                user: changedEntityID("testA", in: aliased),
                definer: changedEntityID("shipping", in: aliased),
                member: "shipping"
            )]
        )
        let other = try analyzeMembers(sources(alias: "OtherReview"))
        XCTAssertEqual(MemberReferences.references(in: other.files), [])
    }

    func testAnAssignmentWritesAMemberWithoutReadingIt() throws {
        let writes: [[MemberSource]] = [
            [
                (
                    "a.py", .python,
                    "class Fetcher:\n    def __init__(self):\n        self.url = \"\"\n",
                    "class Fetcher:\n    def __init__(self):\n        self.url = \"\"\n        self.deadline = 5\n"
                ),
                ("b.py", .python, "class Job:\n    priority = 1\n", "class Job:\n    priority = 1\n    deadline = 10\n")
            ],
            [(
                "counter.py", .python,
                "class Counter:\n    def reset(self):\n        pass\n\n    def start(self):\n        pass\n",
                "class Counter:\n    def reset(self):\n        self.total = 0\n\n    def start(self):\n"
                    + "        self.total = 1\n"
            )],
            [(
                "counter.ts", .typescript,
                "class Counter {\n  reset() {\n    return 0;\n  }\n  start() {\n    return 0;\n  }\n}\n",
                "class Counter {\n  reset() {\n    this.total = 0;\n  }\n  start() {\n    this.total = 1;\n  }\n}\n"
            )]
        ]
        for sources in writes {
            let report = try analyzeMembers(sources)
            XCTAssertEqual(MemberReferences.references(in: report.files), [], sources[0].path)
        }

        // A compound assignment reads the member too.
        let compound = try analyzeMembers([(
            "counter.py", .python,
            "class Counter:\n    def reset(self):\n        pass\n\n    def add(self):\n        pass\n",
            "class Counter:\n    def reset(self):\n        self.total = 0\n\n    def add(self):\n"
                + "        self.total += 1\n"
        )])
        XCTAssertEqual(
            MemberReferences.references(in: compound.files),
            try [MemberReference(
                user: changedEntityID("add", in: compound),
                definer: changedEntityID("reset", in: compound),
                member: "total"
            )]
        )
    }

    func testCommonNamesMatchInAnyCase() throws {
        let reads: [[MemberSource]] = [
            [
                (
                    "f.go", .go,
                    "package p\n\nimport \"os\"\n\nfunc label(f *os.File) string {\n\treturn \"\"\n}\n",
                    "package p\n\nimport \"os\"\n\nfunc label(f *os.File) string {\n\treturn f.Name()\n}\n"
                ),
                (
                    "u.go", .go,
                    "package p\n\ntype User struct {\n\tID int\n}\n",
                    "package p\n\ntype User struct {\n\tID   int\n\tName string\n}\n"
                )
            ],
            [
                (
                    "r.go", .go,
                    "package p\n\ntype Row struct {\n\tCells []string\n}\n",
                    "package p\n\ntype Row struct {\n\tCells []string\n\tLen   int\n}\n"
                ),
                (
                    "s.go", .go,
                    "package p\n\nimport \"strings\"\n\nfunc width(b *strings.Builder) int {\n\treturn 0\n}\n",
                    "package p\n\nimport \"strings\"\n\nfunc width(b *strings.Builder) int {\n\treturn b.Len()\n}\n"
                )
            ]
        ]
        for sources in reads {
            let report = try analyzeMembers(sources)
            XCTAssertEqual(MemberReferences.references(in: report.files), [], sources[0].path)
        }
    }

    func testAGlobalAModuleOrACallResultNamesNoType() throws {
        let reads: [[MemberSource]] = [
            [
                (
                    "app.ts", .typescript,
                    "export function boot() {\n  return 1;\n}\n",
                    "export function boot() {\n  console.info(\"booting\");\n  return 1;\n}\n"
                ),
                (
                    "logger.ts", .typescript,
                    "export class Logger {\n  level = 1;\n}\n",
                    "export class Logger {\n  level = 1;\n  info = \"verbose\";\n}\n"
                )
            ],
            [
                ("box.ts", .typescript, "class Box {\n  w = 1;\n}\n", "class Box {\n  w = 1;\n  depthMm = 2;\n}\n"),
                (
                    "vol.ts", .typescript,
                    "function vol() {\n  return 0;\n}\n",
                    "function vol() {\n  return make().depthMm;\n}\n"
                )
            ],
            [
                ("shape.py", .python, "class Shape:\n    w = 1\n", "class Shape:\n    w = 1\n    depth_mm = 2\n"),
                (
                    "vol.py", .python,
                    "import shapes\n\ndef vol():\n    return 0\n",
                    "import shapes\n\ndef vol():\n    return shapes.depth_mm\n"
                )
            ],
            [
                (
                    "t.go", .go,
                    "package p\n\ntype Base struct {\n\tA int\n}\n",
                    "package p\n\ntype Base struct {\n\tA       int\n\tDepthMm int\n}\n"
                ),
                (
                    "v.go", .go,
                    "package p\n\nimport geo \"example.com/shapes\"\n\nfunc vol() int {\n\treturn 0\n}\n",
                    "package p\n\nimport geo \"example.com/shapes\"\n\nfunc vol() int {\n\treturn geo.DepthMm\n}\n"
                )
            ]
        ]
        for sources in reads {
            let report = try analyzeMembers(sources)
            XCTAssertEqual(MemberReferences.references(in: report.files), [], sources[0].path)
        }
    }

    func testAMethodWhoseBodyAloneChangedDefinesNoMember() throws {
        let bodies: [[MemberSource]] = [
            [
                (
                    "e.go", .go,
                    "package p\n\ntype MyErr struct{ msg string }\n\nfunc (e *MyErr) Error() string {\n"
                        + "\treturn e.msg\n}\n",
                    "package p\n\ntype MyErr struct{ msg string }\n\nfunc (e *MyErr) Error() string {\n"
                        + "\treturn \"my: \" + e.msg\n}\n"
                ),
                (
                    "log.go", .go,
                    "package p\n\nfunc report(err error) string {\n\treturn \"\"\n}\n",
                    "package p\n\nfunc report(err error) string {\n\treturn err.Error()\n}\n"
                )
            ],
            [
                (
                    "job.py",
                    .python,
                    "class Job:\n    def run(self):\n        return 1\n",
                    "class Job:\n    def run(self):\n        return 2\n"
                ),
                (
                    "main.py", .python,
                    "def start(thread):\n    return None\n",
                    "def start(thread):\n    return thread.run()\n"
                )
            ],
            canvas(
                oldRedraw: "func redraw(x: Int) {\n        use(x)\n    }",
                newRedraw: "func redraw(x: Int) {\n        use(x + 1)\n    }"
            )
        ]
        for sources in bodies {
            let report = try analyzeMembers(sources)
            XCTAssertEqual(MemberReferences.references(in: report.files), [], sources[0].path)
        }

        // A method whose parameters change changes its member.
        let signature = try analyzeMembers(canvas(
            oldRedraw: "func redraw(x: Int) {\n        use(x)\n    }",
            newRedraw: "func redraw(x: Int, animated: Bool) {\n        use(x)\n    }"
        ))
        XCTAssertEqual(
            MemberReferences.references(in: signature.files),
            try [MemberReference(
                user: changedEntityID("paint", in: signature),
                definer: changedEntityID("redraw", in: signature),
                member: "redraw"
            )]
        )
    }

    func testAReadThatStopsLandsBeforeTheMemberItReadIsRemoved() throws {
        let report = try analyzeMembers([
            (
                "a.swift", .swift,
                "struct Tray {\n    var w = 1\n    var legacyWidth = 2\n}\n",
                "struct Tray {\n    var w = 1\n}\n"
            ),
            (
                "b.swift", .swift,
                "func size(t: Tray) -> Int {\n    return t.legacyWidth\n}\n",
                "func size(t: Tray) -> Int {\n    return t.w\n}\n"
            )
        ])
        let user = try changedEntityID("size", in: report)
        let definer = try changedEntityID("Tray", in: report)
        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            [MemberReference(user: user, definer: definer, member: "legacyWidth", isRemoval: true)]
        )
        XCTAssertFalse(report.isTangled)

        // Without concerns, each file is its own slice, and the remover's file would come first by path.
        let plan = FlowStackPlanner.plan(report.with(concerns: nil))
        XCTAssertEqual(plan.slices.map { $0.members.map(\.id) }, [[user], [definer]])
        let edge = try XCTUnwrap(plan.edges.first)
        XCTAssertEqual(plan.edges.count, 1)
        XCTAssertEqual(edge.strength, .required)
        XCTAssertEqual(
            edge.dependencies,
            [FlowStackDependency(prerequisite: user, dependent: definer, reason: .member)]
        )
    }

    func testMemberUsesThatFormACycleLandTogether() throws {
        let report = try analyzeMembers([
            (
                "a.swift", .swift,
                "struct Tee {\n    var x = 1\n}\n\nfunc fox(u: Ewe) -> Int {\n    return 1\n}\n",
                "struct Tee {\n    var x = 1\n    var yak = 2\n}\n\nfunc fox(u: Ewe) -> Int {\n    return u.zebra\n}\n"
            ),
            (
                "b.swift", .swift,
                "struct Ewe {\n    var w = 1\n}\n\nfunc gnu(t: Tee) -> Int {\n    return 1\n}\n",
                "struct Ewe {\n    var w = 1\n    var zebra = 2\n}\n\nfunc gnu(t: Tee) -> Int {\n    return t.yak\n}\n"
            )
        ])
        let (tee, fox, ewe, gnu) = try (
            changedEntityID("Tee", in: report),
            changedEntityID("fox", in: report),
            changedEntityID("Ewe", in: report),
            changedEntityID("gnu", in: report)
        )
        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            [
                MemberReference(user: fox, definer: ewe, member: "zebra"),
                MemberReference(user: gnu, definer: tee, member: "yak")
            ].sorted()
        )

        let plan = FlowStackPlanner.plan(report.with(concerns: nil))
        XCTAssertEqual(plan.slices.count, 1)
        XCTAssertEqual(Set(plan.slices[0].members.map(\.id)), [tee, fox, ewe, gnu])
        XCTAssertEqual(
            Set(plan.slices[0].cycle),
            [
                FlowStackDependency(prerequisite: ewe, dependent: fox, reason: .member),
                FlowStackDependency(prerequisite: tee, dependent: gnu, reason: .member)
            ]
        )
    }

    func testOptionalChainsPromotedFieldsAndKeyPathsStillLink() throws {
        let links: [(user: String, definer: String, member: String, sources: [MemberSource])] = [
            ("vol", "Box", "depthMm", [
                (
                    "box.ts",
                    .typescript,
                    "export class Box {\n  w = 1;\n}\n",
                    "export class Box {\n  w = 1;\n  depthMm = 2;\n}\n"
                ),
                (
                    "vol.ts", .typescript,
                    "export function vol(b?: any) {\n  return 1;\n}\n",
                    "export function vol(b?: any) {\n  return b?.depthMm ?? 0;\n}\n"
                )
            ]),
            ("vol", "Base", "DepthMm", [
                (
                    "t.go", .go,
                    "package p\n\ntype Base struct {\n\tA int\n}\n\ntype Outer struct {\n\tB int\n}\n",
                    "package p\n\ntype Base struct {\n\tA int\n\tDepthMm int\n}\n\n"
                        + "type Outer struct {\n\tB int\n\tBase\n}\n"
                ),
                (
                    "v.go", .go,
                    "package p\n\nfunc vol(o Outer) int {\n\treturn 0\n}\n",
                    "package p\n\nfunc vol(o Outer) int {\n\treturn o.DepthMm\n}\n"
                )
            ]),
            ("depths", "Crate", "depthMm", [
                (
                    "c.swift",
                    .swift,
                    "struct Crate {\n    var w = 1\n}\n",
                    "struct Crate {\n    var w = 1\n    var depthMm = 2\n}\n"
                ),
                (
                    "d.swift", .swift,
                    "func depths(_ c: [Crate]) -> [Int] {\n    return []\n}\n",
                    "func depths(_ c: [Crate]) -> [Int] {\n    return c.map(\\.depthMm)\n}\n"
                )
            ])
        ]
        for link in links {
            let report = try analyzeMembers(link.sources)
            XCTAssertEqual(
                MemberReferences.references(in: report.files),
                try [MemberReference(
                    user: changedEntityID(link.user, in: report),
                    definer: changedEntityID(link.definer, in: report),
                    member: link.member
                )],
                link.sources[0].path
            )
        }

        // A comment, a string and a template's text are not reads.
        let text = try analyzeMembers([
            (
                "a.ts",
                .typescript,
                "export class Shape {\n  width = 1;\n}\n",
                "export class Shape {\n  width = 1;\n  heightPx = 2;\n}\n"
            ),
            (
                "b.ts", .typescript,
                "export function area(s: any) {\n  return 1;\n}\n",
                "export function area(s: any) {\n  // uses s.heightPx later\n  const t = \"s.heightPx\";\n"
                    + "  const u = `${s.width}.heightPx`;\n  return t + u;\n}\n"
            )
        ])
        XCTAssertEqual(MemberReferences.references(in: text.files), [])
    }

    // MARK: Helpers

    /// A `Canvas` whose `redraw` changes, and a `paint` that starts calling it through a `canvas`.
    private func canvas(oldRedraw: String, newRedraw: String) -> [MemberSource] {
        [
            (
                "Canvas.swift", .swift,
                "struct Canvas {\n    \(oldRedraw)\n}\n",
                "struct Canvas {\n    \(newRedraw)\n}\n"
            ),
            (
                "Paint.swift", .swift,
                "func paint(canvas: Canvas) {\n    use(canvas)\n}\n",
                "func paint(canvas: Canvas) {\n    canvas.redraw(x: 1)\n}\n"
            )
        ]
    }
}
