@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// What a Swift implicit member can name, and which of several SwiftPM modules' types of one name a reader means.
final class MemberReferenceSwiftScopeTests: XCTestCase {
    func testAnImplicitMemberNamesOnlyACaseOrAStaticMember() throws {
        // `Index` adds a stored `base`, a case `fast` of its `Mode` and a static `empty`; `run` starts reading each
        // as an implicit member, and `depths` reads `base` through a key path.
        let index = { (members: String) in
            "struct Index {\n    enum Mode {\n        case slow\n\(members.isEmpty ? "" : "        case fast\n")    }\n"
                + "    var other = 1\n\(members)}\n"
        }
        let reader = { (body: String) in
            "func run(index: Index, mode: Index.Mode) -> Int {\n    index.read(side: \(body))\n}\n\n"
                + "func depths(_ items: [Index]) -> [Int] {\n    items.map(\(body == ".other" ? "\\.other" : "\\.base"))\n}\n"
        }
        let added = "    let base = 1\n    static let empty = Index()\n"
        let report = try analyzeMembers([
            ("Index.swift", .swift, index(""), index(added)),
            ("Run.swift", .swift, reader(".other"), reader(".base, mode: .fast, from: .empty"))
        ])
        let run = try changedEntityID("run", in: report)
        let indexID = try changedEntityID("Index", in: report)

        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            try [
                MemberReference(user: changedEntityID("depths", in: report), definer: indexID, member: "base"),
                MemberReference(user: run, definer: indexID, member: "empty"),
                MemberReference(user: run, definer: changedEntityID("Mode", in: report), member: "fast")
            ].sorted()
        )
    }

    func testAModulesOwnTypeHidesAnotherModulesTypeOfTheSameName() throws {
        let report = try analyzeMembers([
            state(in: "A", reading: ("other", "other + count")),
            state(in: "B", adding: "count")
        ])

        XCTAssertEqual(MemberReferences.references(in: report.files), [])
    }

    func testAReaderInAnotherModuleMeansTheTypeOfTheModuleItImports() throws {
        for (imports, linked) in [(["B"], "B"), (["A"], "A"), (["A", "B"], nil), ([], nil)] {
            let header = imports.map { "import \($0)\n" }.joined() + "\n"
            let use = { (read: String) in header + "func use(state: State) -> Int {\n    \(read)\n}\n" }
            let report = try analyzeMembers([
                state(in: "A", adding: "count"),
                state(in: "B", adding: "count"),
                ("Sources/C/Use.swift", .swift, use("0"), use("state.count"))
            ])

            XCTAssertEqual(
                MemberReferences.references(in: report.files),
                try linked.map { module in
                    try [MemberReference(
                        user: changedEntityID("use", in: report),
                        definer: entityID("State", at: "Sources/\(module)/State.swift", in: report),
                        member: "count"
                    )]
                } ?? [],
                imports.description
            )
        }
    }

    func testAReaderInAnotherModuleNeedsItsImportEvenWhenOnlyOneModuleDeclaresTheType() throws {
        let use = { (imports: [String], read: String) in
            imports.map { "import \($0)\n" }.joined() + "\nfunc use(state: State) -> Int {\n    \(read)\n}\n"
        }
        // `B` declares `State` and adds `count`.
        for (imports, isLinked) in [([String](), false), (["B"], true)] {
            let report = try analyzeMembers([
                state(in: "B", adding: "count"),
                ("Sources/A/Use.swift", .swift, use(imports, "0"), use(imports, "state.count"))
            ])

            XCTAssertEqual(
                MemberReferences.references(in: report.files),
                isLinked
                    ? try [MemberReference(
                        user: changedEntityID("use", in: report),
                        definer: entityID("State", at: "Sources/B/State.swift", in: report),
                        member: "count"
                    )]
                    : [],
                imports.description
            )
        }

        // `C` extends `B`'s `State` with `count`, which a reader sees only by importing `C`.
        let extensionSource = { (members: String) in
            "import B\n\nextension State {\n    var half: Int { other / 2 }\n\(members)}\n"
        }
        for (imports, isLinked) in [(["B"], false), (["B", "C"], true)] {
            let report = try analyzeMembers([
                state(in: "B"),
                (
                    "Sources/C/StateCount.swift", .swift,
                    extensionSource(""), extensionSource("    var count: Int { other }\n")
                ),
                ("Sources/A/Use.swift", .swift, use(imports, "0"), use(imports, "state.count"))
            ])

            XCTAssertEqual(
                MemberReferences.references(in: report.files),
                isLinked
                    ? try [MemberReference(
                        user: changedEntityID("use", in: report),
                        definer: entityID("State", at: "Sources/C/StateCount.swift", in: report),
                        member: "count"
                    )]
                    : [],
                imports.description
            )
        }
    }

    func testATestTargetMeansItsOwnTypeOrTheModuleItTests() throws {
        // Two test targets each declare a `SplitMix64` and start reading its `count`, which only `BTests`' adds.
        let generator = { (target: String, isAdding: Bool) -> MemberSource in
            let source = { (members: String, body: String) in
                "@testable import B\n\nstruct SplitMix64 {\n    var seed = 1\n\(members)}\n\n"
                    + "func draw(_ splitMix64: SplitMix64) -> Int {\n    \(body)\n}\n"
            }
            return (
                "Tests/\(target)/SplitMix64.swift", .swift,
                source("", "0"), source(isAdding ? "    var count = 2\n" : "", "splitMix64.count")
            )
        }
        let report = try analyzeMembers([
            generator("ATests", false),
            generator("BTests", true),
            (
                "Tests/BTests/Other.swift", .swift,
                "",
                "@testable import B\n\nfunc other(state: State) -> Int {\n    state.count\n}\n"
            ),
            state(in: "B", adding: "count")
        ])

        // `ATests`' `draw` reads its own `SplitMix64.count`, which nothing adds; `other` reads `B`'s `State.count`.
        XCTAssertEqual(
            MemberReferences.references(in: report.files),
            try [
                MemberReference(
                    user: entityID("draw", at: "Tests/BTests/SplitMix64.swift", in: report),
                    definer: entityID("SplitMix64", at: "Tests/BTests/SplitMix64.swift", in: report),
                    member: "count"
                ),
                MemberReference(
                    user: changedEntityID("other", in: report),
                    definer: entityID("State", at: "Sources/B/State.swift", in: report),
                    member: "count"
                )
            ].sorted()
        )
    }

    func testTheSwiftModuleOfAPathIsTheDirectoryUnderSourcesOrTests() {
        XCTAssertEqual(MemberIndex.swiftModule(ofPath: "Sources/App/Frame.swift"), "App")
        XCTAssertEqual(MemberIndex.swiftModule(ofPath: "Sources/App/Views/Frame.swift"), "App")
        XCTAssertEqual(MemberIndex.swiftModule(ofPath: "Packages/Kit/Tests/KitTests/A.swift"), "KitTests")
        XCTAssertNil(MemberIndex.swiftModule(ofPath: "Sources/Frame.swift"))
        XCTAssertNil(MemberIndex.swiftModule(ofPath: "App/Frame.swift"))
    }

    // MARK: Support

    /// `Sources/<module>/State.swift`, whose `State` has a member `other` and adds the member, if any, and whose
    /// `total()` reads `read.old`, then `read.new`.
    private func state(in module: String, adding member: String? = nil, reading read: (String, String) = ("0", "0"))
        -> MemberSource
    {
        let source = { (members: String, body: String) in
            "struct State {\n    var other = 1\n\(members)    func total() -> Int {\n        \(body)\n    }\n}\n"
        }
        return (
            "Sources/\(module)/State.swift", .swift,
            source("", read.0), source(member.map { "    var \($0) = 2\n" } ?? "", read.1)
        )
    }

    /// The ID of the changed entity with the name in the file at the path.
    private func entityID(_ name: String, at path: String, in report: RevisionFlowDeltaReport) throws -> StableID {
        try XCTUnwrap(
            report.entityChanges.first { change in
                change.kind != .unchanged && (change.new ?? change.old).map { $0.name == name && $0.path == path }
                    ?? false
            }?.entityID,
            "\(path): \(name)"
        )
    }
}
