@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Production code never reads members that only test code declares; test code may read either.
final class MemberReferenceBoundaryTests: XCTestCase {
    func testProductionCodeDoesNotLinkToATestDefiner() throws {
        let report = try analyzeMembers([
            (
                "Tests/KitTests/Frame.swift", .swift,
                "struct Frame {\n    var height = 1\n}\n",
                "struct Frame {\n    var height = 1\n    var width = 2\n}\n"
            ),
            (
                "Sources/Kit/Draw.swift", .swift,
                "func draw(frame: Frame) -> Int {\n    return 0\n}\n",
                "func draw(frame: Frame) -> Int {\n    return frame.width\n}\n"
            )
        ])

        XCTAssertEqual(MemberReferences.references(in: report.files), [])
    }

    func testATestDefinerDoesNotMakeAProductionMemberAmbiguous() throws {
        // `item` names no type; `depth` is new and declared once in production, and once more in a test double.
        let report = try analyzeMembers(boxes(reader: "Sources/Kit/Measure.swift"))

        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            try [MemberReference(
                user: changedEntityID("measure", in: report),
                definer: changedEntityID("Box", in: report),
                member: "depth"
            )]
        )
    }

    func testTestCodeSeesEveryDefiner() throws {
        // A test reader sees both declarations of `depth`, so neither is the only one.
        let ambiguous = try analyzeMembers(boxes(reader: "Tests/KitTests/MeasureTests.swift"))
        XCTAssertEqual(MemberReferences.references(in: ambiguous.files), [])

        // A test reader links to test and production definers alike.
        let report = try analyzeMembers([
            (
                "Tests/KitTests/Frame.swift", .swift,
                "struct Frame {\n    var height = 1\n}\n",
                "struct Frame {\n    var height = 1\n    var width = 2\n}\n"
            ),
            (
                "Sources/Kit/Panel.swift", .swift,
                "struct Panel {\n    var height = 1\n}\n",
                "struct Panel {\n    var height = 1\n    var width = 2\n}\n"
            ),
            (
                "Tests/KitTests/DrawTests.swift", .swift,
                "@testable import Kit\n\nfunc draw(frame: Frame, panel: Panel) -> Int {\n    return 0\n}\n",
                "@testable import Kit\n\nfunc draw(frame: Frame, panel: Panel) -> Int {\n"
                    + "    return frame.width + panel.width\n}\n"
            )
        ])
        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            try [
                MemberReference(
                    user: changedEntityID("draw", in: report),
                    definer: changedEntityID("Frame", in: report),
                    member: "width"
                ),
                MemberReference(
                    user: changedEntityID("draw", in: report),
                    definer: changedEntityID("Panel", in: report),
                    member: "width"
                )
            ].sorted()
        )
    }

    func testTheIndexCanLeaveOutTestDeclarations() throws {
        let report = try analyzeMembers(boxes(reader: "Sources/Kit/Measure.swift"))
        let index = MemberIndex(files: report.files)

        XCTAssertEqual(index.containers(declaring: "depth", family: .swift), ["Box", "FakeBox"])
        XCTAssertEqual(index.containers(declaring: "depth", family: .swift, includingTests: false), ["Box"])
        XCTAssertEqual(
            index.containers(declaring: "depth", family: .swift, side: .target, includingTests: false),
            ["Box"]
        )
        XCTAssertEqual(index.containers(declaring: "depth", family: .swift, side: .base, includingTests: false), [])
    }

    // MARK: Support

    /// A production `Box` and a test `FakeBox` that both add `depth`, and a `measure(item:)` at `reader` that starts
    /// reading `item.depth`.
    private func boxes(reader: String) -> [MemberSource] {
        [
            (
                "Sources/Kit/Box.swift", .swift,
                "struct Box {\n    var height = 1\n}\n",
                "struct Box {\n    var height = 1\n    var depth = 2\n}\n"
            ),
            (
                "Tests/KitTests/FakeBox.swift", .swift,
                "struct FakeBox {\n    var height = 1\n}\n",
                "struct FakeBox {\n    var height = 1\n    var depth = 2\n}\n"
            ),
            (
                reader, .swift,
                "func measure() -> Int {\n    let item = input\n    return 0\n}\n",
                "func measure() -> Int {\n    let item = input\n    return item.depth\n}\n"
            )
        ]
    }
}
