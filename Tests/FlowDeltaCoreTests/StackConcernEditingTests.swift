import FlowDeltaCore
import Foundation
import XCTest

final class StackConcernEditingTests: XCTestCase {
    private typealias Fixture = StackFixture

    private let alpha = Fixture.change(.modified, "a", path: "A.swift", lines: 0 ... 2)
    private let beta = Fixture.change(.modified, "b", path: "A.swift", lines: 4 ... 6)
    private let gamma = Fixture.change(.modified, "c", path: "B.swift", lines: 0 ... 2)
    private let delta = Fixture.change(.added, "d", path: "B.swift", lines: 4 ... 6)

    private func report(_ concerns: [FlowConcern]?) -> RevisionFlowDeltaReport {
        Fixture.report(
            [Fixture.File("A.swift", [alpha, beta]), Fixture.File("B.swift", [gamma, delta])],
            concerns: concerns
        )
    }

    private func editedID(_ members: String...) -> StableID {
        StableID(namespace: "edited-concern", components: members)
    }

    func testMergeTakesTheMostSignificantKindAndRegeneratesIDAndTitle() throws {
        var editing = FlowConcernEditing(report: report([
            Fixture.concern("behavior", .behavioral, [gamma]),
            Fixture.concern("rename", .refactoring, [beta]),
            Fixture.concern("format", .cosmetic, [alpha, delta])
        ]))

        try editing.merge(Fixture.ids("format", "rename"))
        XCTAssertEqual(editing.concerns.map(\.id), [StableID(rawValue: "behavior"), editedID("a", "b", "d")])
        let merged = editing.concerns[1]
        XCTAssertEqual(merged.kind, .refactoring)
        XCTAssertEqual(merged.title, "Renames, moves and rewrites")
        XCTAssertEqual(merged.memberIDs, Fixture.ids("a", "b", "d"))

        try editing.merge([merged.id, StableID(rawValue: "behavior")])
        XCTAssertEqual(editing.concerns.count, 1)
        XCTAssertEqual(editing.concerns[0].id, editedID("a", "b", "c", "d"))
        XCTAssertEqual(editing.concerns[0].kind, .behavioral)
        XCTAssertEqual(editing.concerns[0].title, "`a` and 3 related changes")
        XCTAssertEqual(editing.concerns[0].memberIDs, Fixture.ids("a", "b", "c", "d"))
        XCTAssertEqual(editing.report.concerns, editing.concerns)
    }

    func testMergesGiveTheSameConcernsInAnyOrder() throws {
        let concerns = [
            Fixture.concern("one", .behavioral, [alpha], links: [Fixture.reference(alpha, alpha)]),
            Fixture.concern("two", .behavioral, [beta], links: [Fixture.reference(beta, beta)]),
            Fixture.concern("three", .cosmetic, [gamma, delta])
        ]
        var forward = FlowConcernEditing(report: report(concerns))
        try forward.merge(Fixture.ids("one", "two"))
        // "one" now names the merged concern.
        try forward.merge(Fixture.ids("three", "one"))

        var backward = FlowConcernEditing(report: report(concerns))
        try backward.merge(Fixture.ids("three", "two"))
        try backward.merge(Fixture.ids("two", "one"))

        var once = FlowConcernEditing(report: report(concerns))
        try once.merge(Fixture.ids("two", "three", "one"))

        XCTAssertEqual(forward.concerns, backward.concerns)
        XCTAssertEqual(forward.concerns, once.concerns)
        XCTAssertEqual(forward.concerns.map(\.id), [editedID("a", "b", "c", "d")])
        XCTAssertEqual(forward.concerns[0].links, [Fixture.reference(alpha, alpha), Fixture.reference(beta, beta)])
        XCTAssertEqual(forward.currentID(of: StableID(rawValue: "three")), editedID("a", "b", "c", "d"))
    }

    func testMoveRegeneratesBothConcernsAndLinksFollowTheirFromMember() throws {
        let toB = Fixture.reference(alpha, beta)
        let toA = FlowConcernLink(from: StableID(rawValue: "b"), to: StableID(rawValue: "a"), reason: .call)
        var editing = FlowConcernEditing(report: report([
            Fixture.concern("one", .behavioral, [alpha, beta], links: [toB, toA]),
            Fixture.concern("two", .cosmetic, [gamma, delta])
        ]))

        try editing.move(member: StableID(rawValue: "b"), to: StableID(rawValue: "two"))

        let source = try XCTUnwrap(editing.concerns.first { $0.memberIDs == Fixture.ids("a") })
        let destination = try XCTUnwrap(editing.concerns.first { $0.memberIDs == Fixture.ids("b", "c", "d") })
        XCTAssertEqual(source.id, editedID("a"))
        XCTAssertEqual(source.kind, .behavioral)
        XCTAssertEqual(source.title, "`a`")
        XCTAssertEqual(source.links, [toB])
        XCTAssertEqual(destination.id, editedID("b", "c", "d"))
        XCTAssertEqual(destination.kind, .behavioral, "a moved member keeps its concern's significance")
        XCTAssertEqual(destination.title, "`b` and 2 related changes")
        XCTAssertEqual(destination.links, [toA])
        XCTAssertEqual(editing.currentID(of: StableID(rawValue: "one")), source.id)
        XCTAssertEqual(editing.currentID(of: StableID(rawValue: "two")), destination.id)

        // Moving it back restores the original groups under derived IDs.
        try editing.move(member: StableID(rawValue: "b"), to: StableID(rawValue: "one"))
        XCTAssertEqual(editing.concerns.map(\.memberIDs), [Fixture.ids("a", "b"), Fixture.ids("c", "d")])
        XCTAssertEqual(editing.concerns.map(\.id), [editedID("a", "b"), editedID("c", "d")])
        XCTAssertEqual(editing.currentID(of: editedID("a")), editedID("a", "b"))
        XCTAssertEqual(editing.currentID(of: editedID("b", "c", "d")), editedID("c", "d"))

        // Moving it out again reuses the derived IDs, and every earlier ID still resolves.
        try editing.move(member: StableID(rawValue: "b"), to: StableID(rawValue: "two"))
        for (name, expected) in [("one", editedID("a")), ("two", editedID("b", "c", "d"))] {
            XCTAssertEqual(editing.currentID(of: StableID(rawValue: name)), expected)
        }
        XCTAssertEqual(editing.currentID(of: editedID("a", "b")), editedID("a"))
        XCTAssertEqual(editing.currentID(of: editedID("a")), editedID("a"))
    }

    func testMoveRemovesAConcernItEmpties() throws {
        var editing = FlowConcernEditing(report: report([
            Fixture.concern("one", .behavioral, [alpha, beta, gamma]),
            Fixture.concern("two", .refactoring, [delta])
        ]))

        try editing.move(member: StableID(rawValue: "d"), to: StableID(rawValue: "one"))

        XCTAssertEqual(editing.concerns.map(\.id), [editedID("a", "b", "c", "d")])
        XCTAssertNil(editing.currentID(of: StableID(rawValue: "two")))
        XCTAssertThrowsError(try editing.merge(Fixture.ids("one", "two"))) { error in
            XCTAssertEqual(error as? FlowConcernEditError, .unknownConcern(StableID(rawValue: "two")))
        }
    }

    func testEditsRejectUnknownConcernsAndMembersAndSkipNoOps() throws {
        let original = report([
            Fixture.concern("one", .behavioral, [alpha, beta]),
            Fixture.concern("two", .cosmetic, [gamma, delta])
        ])
        var editing = FlowConcernEditing(report: original)

        XCTAssertThrowsError(try editing.merge(Fixture.ids("one", "nope"))) { error in
            XCTAssertEqual(error as? FlowConcernEditError, .unknownConcern(StableID(rawValue: "nope")))
        }
        XCTAssertThrowsError(try editing.move(member: StableID(rawValue: "zz"), to: StableID(rawValue: "one"))) {
            XCTAssertEqual($0 as? FlowConcernEditError, .unknownMember(StableID(rawValue: "zz")))
        }
        XCTAssertThrowsError(try editing.move(member: StableID(rawValue: "a"), to: StableID(rawValue: "nope"))) {
            XCTAssertEqual($0 as? FlowConcernEditError, .unknownConcern(StableID(rawValue: "nope")))
        }
        try editing.merge(Fixture.ids("one", "one"))
        try editing.merge([])
        try editing.move(member: StableID(rawValue: "a"), to: StableID(rawValue: "one"))
        XCTAssertEqual(editing.report, original)
        XCTAssertEqual(editing.currentID(of: StableID(rawValue: "one")), StableID(rawValue: "one"))
    }

    func testReportWithoutConcernsStartsWithOneBehavioralConcernPerFile() throws {
        let unchanged = Fixture.change(.unchanged, "u", path: "A.swift", lines: 8 ... 9)
        let bare = Fixture.report([Fixture.File("A.swift", [beta, unchanged, alpha]), Fixture.File("B.swift", [gamma])])
        var editing = FlowConcernEditing(report: bare)

        let fileA = StableID(namespace: "file-concern", components: ["A.swift"])
        let fileB = StableID(namespace: "file-concern", components: ["B.swift"])
        XCTAssertEqual(editing.concerns.map(\.id), [fileA, fileB])
        XCTAssertEqual(editing.concerns.map(\.memberIDs), [Fixture.ids("a", "b"), Fixture.ids("c")])
        XCTAssertEqual(editing.concerns.map(\.kind), [.behavioral, .behavioral])
        XCTAssertEqual(editing.concerns.map(\.title), ["Changes in `A.swift`", "Changes in `B.swift`"])

        try editing.apply(.merge([fileB, fileA]))
        XCTAssertEqual(editing.concerns.map(\.id), [editedID("a", "b", "c")])
    }

    func testConcernsThatMissChangesKeepTheirIDsAndTheRestFormFileConcerns() {
        let partial = report([
            Fixture.concern(
                "one",
                .refactoring,
                [beta, Fixture.change(.unchanged, "gone", path: "A.swift", lines: 9 ... 9)]
            ),
            Fixture.concern("dup", .behavioral, [beta, delta])
        ])
        let editing = FlowConcernEditing(report: partial)

        XCTAssertEqual(
            editing.concerns.map(\.id),
            [
                StableID(rawValue: "dup"),
                StableID(namespace: "file-concern", components: ["A.swift"]),
                StableID(namespace: "file-concern", components: ["B.swift"]),
                StableID(rawValue: "one")
            ]
        )
        XCTAssertEqual(
            editing.concerns.map(\.memberIDs),
            [Fixture.ids("d"), Fixture.ids("a"), Fixture.ids("c"), Fixture.ids("b")]
        )
    }

    func testEditsRoundTripAsJSON() throws {
        let edits: [FlowConcernEdit] = [
            .merge(Fixture.ids("one", "two")),
            .move(member: StableID(rawValue: "a"), to: StableID(rawValue: "two"))
        ]
        let data = try JSONEncoder().encode(edits)
        XCTAssertEqual(try JSONDecoder().decode([FlowConcernEdit].self, from: data), edits)
    }
}
