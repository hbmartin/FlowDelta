import FlowDeltaCore
import FlowDeltaExport
import XCTest

final class StackPlanMemberEdgeTests: XCTestCase {
    private typealias Fixture = StackPlanFixture

    func testTextSaysWhichSliceUsesAMemberThatAnEarlierSliceAdds() {
        let plan = Fixture.plan(
            [
                Fixture.Slice(
                    name: "node",
                    title: "`SyntaxNode`",
                    members: [Fixture.member("SyntaxNode", "Profile.swift", .modified, line: 93)],
                    files: [Fixture.file("Profile.swift", "Profile.swift", "node")]
                ),
                Fixture.Slice(
                    name: "builder",
                    title: "`lowerSwitch`",
                    members: [Fixture.member("lowerSwitch", "Builder.swift", .modified, line: 259)],
                    files: [Fixture.file("Builder.swift", "Builder.swift", "builder")]
                )
            ],
            edges: [Fixture.edge(
                "node",
                "builder",
                .required,
                [Fixture.dependency("SyntaxNode", "lowerSwitch", .member)]
            )]
        )

        let text = FlowStackPlanRenderer().text(plan)

        XCTAssertTrue(
            text.contains(
                "   After 1 (required): lowerSwitch() and SyntaxNode() share a member that one adds, changes or removes"
                    + " and the other uses\n"
            ),
            text
        )
    }
}
