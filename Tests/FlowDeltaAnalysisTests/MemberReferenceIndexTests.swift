@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// The member index that member references and call resolution share: each dotted name's receiver by its token's
/// offset, the types that declare each member, and each file side's imports.
final class MemberReferenceIndexTests: XCTestCase {
    private static let swiftSource = """
    struct Canvas {
        var width = 1
        func draw() -> Int { 1 }
    }
    typealias Board = Canvas
    func make() -> Canvas { Canvas() }
    struct Panel {
        let label = ""
        func render(canvas: Canvas, items: [Int]) -> Int {
            self.label.count + canvas.draw() + Canvas().draw() + make().draw() + Board.zero + items[0].bitWidth + .zero
        }
    }

    """

    func testEachDottedNameHasItsReceiverByOffset() throws {
        let report = try analyzeMembers([("a.swift", .swift, "struct Old {}\n", Self.swiftSource)])
        let index = MemberIndex(files: report.files)
        let render = try entity("render", in: report, side: .target)
        let reads = try XCTUnwrap(index.reads(of: render, side: .target))

        XCTAssertEqual(receivers(of: "label", in: render, reads: reads), [.type("Panel")])
        XCTAssertEqual(receivers(of: "count", in: render, reads: reads), [.variable("label")])
        XCTAssertEqual(
            receivers(of: "draw", in: render, reads: reads),
            [.variable("canvas"), .type("Canvas"), .type("Canvas")]
        )
        XCTAssertEqual(receivers(of: "zero", in: render, reads: reads), [.type("Canvas"), .implicit])
        XCTAssertEqual(receivers(of: "bitWidth", in: render, reads: reads), [.opaque])
        // The offsets index the same receivers as the dotted reads by name, in source order. A bare name such as
        // `make` reads through implicit `self` and has no dotted name's offset.
        XCTAssertEqual(reads.receivers["draw"], [.variable("canvas"), .type("Canvas"), .type("Canvas")])
        XCTAssertEqual(reads.receiverAt.count, 8)
        XCTAssertEqual(reads.receivers["make"], [.type("Panel")])
        XCTAssertNil(reads.receiverAt[render.body.range.start.utf16Offset])
    }

    func testOtherLanguagesRecordTheirReceivers() throws {
        let report = try analyzeMembers([
            (
                "client.ts", .typescript, "",
                "export class Client {\n  send() {\n    return this.open() + client.open() + new Client().open()"
                    + " + console.log();\n  }\n}\n"
            ),
            (
                "a.py", .python, "",
                "import json\n\nclass A:\n    def wait(self):\n        self.timeout = 1\n"
                    + "        return self.poll() + json.dumps(self)\n"
            ),
            (
                "panel.go", .go, "",
                "package ui\n\nimport (\n\t\"fmt\"\n\tal \"example.com/x/align\"\n)\n\n"
                    + "func (p *Panel) Area() int {\n\tfmt.Println(al.Center())\n\treturn p.Width()\n}\n"
            )
        ])
        let index = MemberIndex(files: report.files)
        let send = try entity("send", in: report, side: .target)
        let sendReads = try XCTUnwrap(index.reads(of: send, side: .target))
        XCTAssertEqual(
            receivers(of: "open", in: send, reads: sendReads),
            [.type("Client"), .variable("client"), .type("Client")]
        )
        XCTAssertEqual(receivers(of: "log", in: send, reads: sendReads), [.opaque])

        let wait = try entity("wait", in: report, side: .target)
        let waitReads = try XCTUnwrap(index.reads(of: wait, side: .target))
        XCTAssertEqual(receivers(of: "poll", in: wait, reads: waitReads), [.type("A")])
        XCTAssertEqual(receivers(of: "dumps", in: wait, reads: waitReads), [.opaque])
        // A plain assignment's target is a write, not a read, but its receiver is still recorded.
        XCTAssertEqual(receivers(of: "timeout", in: wait, reads: waitReads), [.type("A")])
        XCTAssertNil(waitReads.receivers["timeout"])

        let area = try entity("Area", in: report, side: .target)
        let areaReads = try XCTUnwrap(index.reads(of: area, side: .target))
        XCTAssertEqual(receivers(of: "Width", in: area, reads: areaReads), [.type("Panel")])
        XCTAssertEqual(receivers(of: "Println", in: area, reads: areaReads), [.opaque])
        XCTAssertEqual(receivers(of: "Center", in: area, reads: areaReads), [.opaque])
        XCTAssertEqual(index.imports(ofPath: "panel.go", side: .target), ["fmt", "al"])
        XCTAssertEqual(index.imports(ofPath: "a.py", side: .target), ["json"])
        XCTAssertEqual(index.imports(ofPath: "panel.go", side: .base), [])
    }

    func testTheIndexListsEachMembersDeclaringTypesOnEachSide() throws {
        let report = try analyzeMembers([
            ("a.swift", .swift, "struct Canvas {\n    var width = 1\n}\n", "struct Canvas {\n    var width = 1\n}\n"),
            (
                "b.swift", .swift,
                "struct Frame {\n    var height = 1\n}\n",
                "struct Frame {\n    var height = 1\n    var width = 2\n    func layout() {}\n}\n"
            ),
            ("c.ts", .typescript, "", "class Frame {\n  width = 1;\n}\n")
        ])
        let index = MemberIndex(files: report.files)

        // The unchanged `Canvas` still declares `width`.
        XCTAssertEqual(index.containers(declaring: "width", family: .swift, side: .base), ["Canvas"])
        XCTAssertEqual(index.containers(declaring: "width", family: .swift, side: .target), ["Canvas", "Frame"])
        XCTAssertEqual(index.containers(declaring: "width", family: .swift), ["Canvas", "Frame"])
        XCTAssertEqual(index.containers(declaring: "layout", family: .swift), ["Frame"])
        XCTAssertEqual(index.containers(declaring: "width", family: .script), ["Frame"])
        XCTAssertEqual(index.containers(declaring: "depth", family: .swift), [])
        XCTAssertEqual(index.typeNames.declared[.swift], ["Canvas", "Frame"])
        XCTAssertTrue(MemberIndex.isCommon("Count"))
        XCTAssertFalse(MemberIndex.isCommon("flowCaseSourceHeader"))
    }

    func testAReceiverCanEndAtAnyToken() throws {
        let report = try analyzeMembers([(
            "a.js", .javascript, "",
            "function f(frames) {\n  const {width} = frame;\n  const {height} = Frame();\n"
                + "  const {depth} = frames[0];\n}\n"
        )])
        let index = MemberIndex(files: report.files)
        let function = try entity("f", in: report, side: .target)
        let reader = try XCTUnwrap(index.reader(forPath: "a.js", side: .target))
        let tokens = reader.tokens(of: function)
        let context = reader.readingContext(of: function, language: .javascript)
        func receiver(before text: String) throws -> MemberReceiver {
            let semicolon = try XCTUnwrap(
                tokens.indices.dropFirst().first { tokens[$0].text == ";" && tokens[$0 - 1].text == text }
            )
            return reader.receiver(at: semicolon - 1, in: tokens, context: context)
        }

        XCTAssertEqual(try receiver(before: "frame"), .variable("frame"))
        XCTAssertEqual(try receiver(before: ")"), .type("Frame"))
        XCTAssertEqual(try receiver(before: "]"), .opaque)
        XCTAssertEqual(reader.receiver(at: tokens.count, in: tokens, context: context), .opaque)
        XCTAssertEqual(reader.receiver(at: -1, in: tokens, context: context), .opaque)
        XCTAssertNil(index.reader(forPath: "b.js", side: .target))
    }

    func testACallWhoseArgumentInterpolatesAStringStillNamesItsType() throws {
        // Swift opens an interpolation with `\(` or `\#(` and closes it with a plain `)`.
        let source = """
        struct Canvas {
            var width = 1
        }
        struct Panel {
            func render(n: Int) -> Int {
                Canvas(label: "\\(n)").width + Canvas(label: #"\\#(n)"#).width + Canvas(label: "(").width
            }
        }

        """
        let report = try analyzeMembers([("a.swift", .swift, "", source)])
        let render = try entity("render", in: report, side: .target)
        let reads = try XCTUnwrap(MemberIndex(files: report.files).reads(of: render, side: .target))

        XCTAssertEqual(receivers(of: "width", in: render, reads: reads), Array(repeating: .type("Canvas"), count: 3))
    }

    func testCallResultsAreLinearInTheBody() throws {
        /// A `render` method whose `lines` lines each read a member of a call whose argument interpolates a string,
        /// and the index of its file.
        func body(lines: Int) throws -> (render: SourceEntity, index: MemberIndex) {
            let statements = (1 ... lines).map { "        let v\($0) = Canvas(label: \"\\(v\($0 - 1))\").width\n" }
            let text = "struct Canvas {\n    var width = 1\n}\nstruct Panel {\n    func render() -> Int {\n"
                + "        let v0 = 0\n" + statements.joined() + "        return v\(lines)\n    }\n}\n"
            let snapshot = SourceSnapshot(
                path: "a.swift",
                revision: RevisionIdentity("t"),
                language: .swift,
                text: text
            )
            let entities = try SourceAnalyzer().parse(snapshot, limits: AnalysisLimits()).entities
            let file = FileFlowDelta(
                comparison: FileComparison(old: nil, new: snapshot),
                entityChanges: entities.map { EntityChange(kind: .added, old: nil, new: $0, confidence: nil) },
                functionDeltas: []
            )
            return try (XCTUnwrap(entities.first { $0.name == "render" }), MemberIndex(files: [file]))
        }
        let small = try body(lines: 100)
        let reads = try XCTUnwrap(small.index.reads(of: small.render, side: .target))
        XCTAssertEqual(reads.receivers["width"], Array(repeating: .type("Canvas"), count: 100))

        let ratio = try growth(from: 750) { lines in
            let (render, index) = try body(lines: lines)
            return { _ = index.reads(of: render, side: .target) }
        }
        // About 4 in a debug build; when an interpolation's `)` sent each scan back to the body's start, about 12.
        XCTAssertLessThan(ratio, 8, "the member reads of a body four times as long took \(ratio) times as long")
    }

    func testTheIndexDoesNotDependOnFileOrder() throws {
        let report = try analyzeMembers([
            ("a.swift", .swift, "struct Old {}\n", Self.swiftSource),
            ("b.swift", .swift, "struct Frame {}\n", "struct Frame {\n    var width = 1\n}\n")
        ])
        let render = try entity("render", in: report, side: .target)
        let forward = MemberIndex(files: report.files)
        let reversed = MemberIndex(files: report.files.reversed())

        XCTAssertEqual(
            forward.reads(of: render, side: .target)?.receiverAt,
            reversed.reads(of: render, side: .target)?.receiverAt
        )
        XCTAssertEqual(
            forward.containers(declaring: "width", family: .swift),
            reversed.containers(declaring: "width", family: .swift)
        )
    }

    // MARK: Support

    private func entity(_ name: String, in report: RevisionFlowDeltaReport, side: MemberIndex.Side) throws
        -> SourceEntity
    {
        try XCTUnwrap(
            report.entityChanges.lazy.compactMap { side == .base ? $0.old : $0.new }.first { $0.name == name },
            name
        )
    }

    /// The recorded receiver of each name with the text after `.` or `?.` in the entity, in source order.
    private func receivers(of name: String, in entity: SourceEntity, reads: MemberReads) -> [MemberReceiver?] {
        let tokens = MemberDeclarations.leaves(of: entity.body)
        return tokens.indices.dropFirst()
            .filter { tokens[$0].text == name && (tokens[$0 - 1].text == "." || tokens[$0 - 1].text == "?.") }
            .map { reads.receiverAt[tokens[$0].range.start.utf16Offset] }
    }
}
