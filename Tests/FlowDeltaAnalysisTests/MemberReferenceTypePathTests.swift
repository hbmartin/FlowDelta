@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// Swift types that share their last name, such as `FeatureA.State` and `FeatureB.State`, which member links tell
/// apart by their full paths.
final class MemberReferenceTypePathTests: XCTestCase {
    func testAReadThroughTheOwnTypeLinksOnlyToThatType() throws {
        // Both `State`s add `count`; `FeatureA.State.total()` starts reading its own.
        for read in ["count", "self.count"] {
            let report = try analyzeMembers(states(
                featureA: ("", "        var count = 2\n"),
                featureB: ("", "        var count = 2\n"),
                total: ("other", "other + \(read)")
            ))

            XCTAssertEqual(
                MemberReferences.references(in: report.files),
                try [MemberReference(
                    user: changedEntityID("total", in: report),
                    definer: changedEntityID("State", in: "FeatureA", of: report),
                    member: "count"
                )],
                read
            )
        }
    }

    func testAMethodInADottedExtensionReadsItsType() throws {
        let extensionSource = { (read: String) in
            "extension FeatureA.State {\n    func more() -> Int {\n        \(read)\n    }\n}\n"
        }
        let report = try analyzeMembers(states(
            featureA: ("", "        var count = 2\n"),
            featureB: ("", ""),
            total: ("other", "other")
        ) + [("More.swift", .swift, extensionSource("other"), extensionSource("other + count"))])

        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            try [MemberReference(
                user: changedEntityID("more", in: report),
                definer: changedEntityID("State", in: "FeatureA", of: report),
                member: "count"
            )]
        )
    }

    func testATypeNameThatSeveralTypesShareLinksOnlyWhereItMeansOne() throws {
        // Both `State`s add a static `zero`, and both add `tally`.
        let members = "        static let zero = 0\n        var tally = 0\n"
        let readers = """
        func top() -> Int {
            let state = input
            let item = input
            State.zero + state.tally + item.tally
        }

        extension FeatureB {
            static func inside() -> Int {
                let state = input
                let item = input
                State.zero + state.tally + item.tally
            }
        }

        """
        let report = try analyzeMembers(states(
            featureA: ("", members),
            featureB: ("", members),
            total: ("other", "other")
        ) + [("Readers.swift", .swift, readers.replacingOccurrences(
            of: "State.zero + state.tally + item.tally",
            with: "0"
        ), readers)])
        let featureB = try changedEntityID("State", in: "FeatureB", of: report)

        // A top-level function cannot tell the `State`s apart, nor can an `item` that names no type; inside
        // `FeatureB`, `State` and `state` mean `FeatureB.State`.
        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            try [
                MemberReference(user: changedEntityID("inside", in: report), definer: featureB, member: "tally"),
                MemberReference(user: changedEntityID("inside", in: report), definer: featureB, member: "zero")
            ].sorted()
        )
    }

    func testTheIndexKnowsTypesByTheirFullPaths() throws {
        let more = "extension FeatureA.State {\n    func more() -> Int {\n        count\n    }\n}\n"
        let report = try analyzeMembers(states(
            featureA: ("", "        var count = 2\n"),
            featureB: ("", "        var count = 2\n"),
            total: ("other", "other")
        ) + [("More.swift", .swift, "", more), ("Top.swift", .swift, "", "func top() -> Int {\n    0\n}\n")])
        let index = MemberIndex(files: report.files)
        let entities = report.entityChanges.compactMap(\.new)
        let method = try XCTUnwrap(entities.first { $0.name == "more" })
        let dottedExtension = try XCTUnwrap(entities.first { $0.kind == .typeExtension })
        let top = try MemberScope(of: XCTUnwrap(entities.first { $0.name == "top" }), family: .swift, side: .target)
        let inside = MemberScope(of: method, family: .swift, side: .target)

        XCTAssertEqual(MemberIndex.typePath(of: method), ["FeatureA", "State"])
        XCTAssertEqual(MemberIndex.typePath(of: dottedExtension), ["FeatureA", "State"])
        XCTAssertEqual(top.typePath, [])
        XCTAssertEqual(
            index.typePaths(declaring: "count", family: .swift),
            [["FeatureA", "State"], ["FeatureB", "State"]]
        )
        XCTAssertEqual(index.containers(declaring: "count", family: .swift), ["State"])
        XCTAssertEqual(index.containers(declaring: "more", family: .swift), ["State"])
        // A name means the type nested in or around the reader's, else a top-level one, else the only one.
        XCTAssertEqual(index.resolve(type: "State", in: inside), ["FeatureA", "State"])
        XCTAssertEqual(index.resolve(type: "FeatureB.State", in: inside), ["FeatureB", "State"])
        XCTAssertEqual(index.resolve(type: "FeatureA", in: top), ["FeatureA"])
        XCTAssertNil(index.resolve(type: "State", in: top))
        XCTAssertNil(index.resolve(type: "Missing", in: top))
        // A Swift module's types share one namespace.
        XCTAssertTrue(index.canSee(type: ["FeatureB", "State"], in: "FeatureB.swift", from: top))
    }

    // MARK: Support

    /// `FeatureA.State` and `FeatureB.State`, each with a member `other` and the changes to their own bodies, and
    /// `FeatureA.State.total()`, which returns `total.old`, then `total.new`.
    private func states(
        featureA: (old: String, new: String),
        featureB: (old: String, new: String),
        total: (old: String, new: String)
    ) -> [MemberSource] {
        let featureASource = { (members: String, read: String) in
            "enum FeatureA {\n    struct State {\n        var other = 1\n\(members)"
                + "        func total() -> Int {\n            \(read)\n        }\n    }\n}\n"
        }
        let featureBSource = { (members: String) in
            "enum FeatureB {\n    struct State {\n        var other = 1\n\(members)    }\n}\n"
        }
        return [
            (
                "FeatureA.swift", .swift,
                featureASource(featureA.old, total.old), featureASource(featureA.new, total.new)
            ),
            ("FeatureB.swift", .swift, featureBSource(featureB.old), featureBSource(featureB.new))
        ]
    }
}
