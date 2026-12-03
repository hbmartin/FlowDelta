@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// A change to a member's value or body alone: one concern with a new typed read of it, but no stack-plan order.
final class MemberReferenceBodyOnlyTests: XCTestCase {
    func testABodyOnlyChangeLinksOnlyThroughATypedReceiver() throws {
        let redraw = (
            old: "func redraw(x: Int) {\n        use(x)\n    }",
            new: "func redraw(x: Int) {\n        use(x + 1)\n    }"
        )
        // A variable named after `Canvas`, its constructor, and a callable that returns it name the type.
        for call in ["canvas.redraw(x: 1)", "Canvas().redraw(x: 1)", "make().redraw(x: 1)"] {
            let report = try analyzeMembers(canvas(oldRedraw: redraw.old, newRedraw: redraw.new, call: call))
            XCTAssertEqual(
                MemberReferences.references(in: report.files),
                try [MemberReference(
                    user: changedEntityID("paint", in: report),
                    definer: changedEntityID("redraw", in: report),
                    member: "redraw",
                    isBodyOnly: true
                )],
                call
            )
        }

        // The fallback needs a name that is new everywhere, which a body-only change's name is not.
        let untyped: [[MemberSource]] = [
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
            canvas(oldRedraw: redraw.old, newRedraw: redraw.new, call: "item.redraw(x: 1)")
        ]
        for sources in untyped {
            let report = try analyzeMembers(sources)
            XCTAssertEqual(MemberReferences.references(in: report.files), [], sources[0].path)
        }

        // A method whose parameters change changes its member.
        let signature = try analyzeMembers(canvas(
            oldRedraw: redraw.old,
            newRedraw: "func redraw(x: Int, animated: Bool) {\n        use(x)\n    }",
            call: "canvas.redraw(x: 1)"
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

    func testABodyOnlyChangeJoinsAConcernButOrdersNoSlices() throws {
        // A test that starts reading a computed property is one concern with the property's new body.
        for read in ["shape.area", "make().area"] {
            let report = try analyzeMembers(shape(read: read))
            XCTAssertEqual(report.concerns?.map(\.kind), [.behavioral], read)
            XCTAssertFalse(report.isTangled, read)
            let grouped = FlowStackPlanner.plan(report)
            XCTAssertEqual(grouped.slices.count, 1, read)

            let plan = FlowStackPlanner.plan(report.with(concerns: nil))
            XCTAssertEqual(plan.slices.count, 2, read)
            XCTAssertEqual(plan.edges.filter { $0.strength == .required }, [], read)
            XCTAssertFalse(plan.edges.flatMap(\.dependencies).contains { $0.reason == .member }, read)
        }

        // Through an untyped receiver, the two stay apart.
        let untyped = try analyzeMembers(shape(read: "item.area"))
        XCTAssertEqual(MemberReferences.references(in: untyped.files), [])
        XCTAssertTrue(untyped.isTangled)
        let plan = FlowStackPlanner.plan(untyped.with(concerns: nil))
        XCTAssertEqual(plan.edges.filter { $0.strength == .required }, [])
    }

    // MARK: Helpers

    /// A `Canvas` whose `redraw` changes, and a `paint` that starts calling it with `call`.
    private func canvas(oldRedraw: String, newRedraw: String, call: String) -> [MemberSource] {
        [
            (
                "Canvas.swift", .swift,
                "struct Canvas {\n    \(oldRedraw)\n}\n",
                "struct Canvas {\n    \(newRedraw)\n}\n"
            ),
            (
                "Paint.swift", .swift,
                "func make() -> Canvas {\n    return Canvas()\n}\n\nfunc paint(canvas: Canvas, item: Item) {\n"
                    + "    use(canvas)\n}\n",
                "func make() -> Canvas {\n    return Canvas()\n}\n\nfunc paint(canvas: Canvas, item: Item) {\n"
                    + "    \(call)\n}\n"
            )
        ]
    }

    /// A `Shape` whose computed `area` changes its body, and a `report` that starts reading it with `read`.
    private func shape(read: String) -> [MemberSource] {
        [
            (
                "Shape.swift", .swift,
                "struct Shape {\n    var w = 1\n    var area: Int { w * 2 }\n}\n",
                "struct Shape {\n    var w = 1\n    var area: Int { w * 3 }\n}\n"
            ),
            (
                "Report.swift", .swift,
                "func make() -> Shape {\n    return Shape()\n}\n\nfunc report(shape: Shape, item: Item) -> Int {\n"
                    + "    return 0\n}\n",
                "func make() -> Shape {\n    return Shape()\n}\n\nfunc report(shape: Shape, item: Item) -> Int {\n"
                    + "    return \(read)\n}\n"
            )
        ]
    }
}
