import FlowDeltaCore
import Foundation
import XCTest

final class StackPlannerTests: XCTestCase {
    private typealias Fixture = StackFixture

    private func id(_ value: String) -> StableID {
        StableID(rawValue: value)
    }

    func testSlicesLandCosmeticThenRefactoringThenBehaviorInSourceOrder() {
        let late = Fixture.change(.modified, "late", path: "Z.swift", lines: 0 ... 2)
        let early = Fixture.change(.modified, "early", path: "A.swift", lines: 0 ... 2)
        let rename = Fixture.change(.renamed, "rename", path: "M.swift", lines: 0 ... 2)
        let format = Fixture.change(.modified, "format", path: "Q.swift", lines: 0 ... 2)
        let report = Fixture.report(
            [
                Fixture.File("Z.swift", [late]), Fixture.File("A.swift", [early]),
                Fixture.File("M.swift", [rename]), Fixture.File("Q.swift", [format])
            ],
            concerns: [
                Fixture.concern("late", .behavioral, [late]),
                Fixture.concern("early", .behavioral, [early]),
                Fixture.concern("rename", .refactoring, [rename]),
                Fixture.concern("format", .cosmetic, [format])
            ]
        )

        let plan = FlowStackPlanner.plan(report)

        XCTAssertEqual(plan.slices.map(\.id), Fixture.ids("format", "rename", "early", "late"))
        XCTAssertEqual(plan.slices.map(\.kind), [.cosmetic, .refactoring, .behavioral, .behavioral])
        XCTAssertEqual(plan.slices.map(\.title), ["format", "rename", "early", "late"])
        XCTAssertEqual(plan.slices.map(\.concernIDs), [[id("format")], [id("rename")], [id("early")], [id("late")]])
        XCTAssertEqual(
            plan.slices[1].members,
            [FlowStackMember(id: id("rename"), qualifiedName: "rename()", path: "M.swift", change: .renamed, line: 0)]
        )
        XCTAssertEqual(plan.slices.map { $0.files.map(\.path) }, [["Q.swift"], ["M.swift"], ["A.swift"], ["Z.swift"]])
        XCTAssertEqual(
            plan.slices[0].files,
            [FlowStackFile(oldPath: "Q.swift", newPath: "Q.swift", sliceIDs: [id("format")])]
        )
        XCTAssertTrue(plan.edges.isEmpty)
        XCTAssertTrue(plan.isFileAligned)
        XCTAssertEqual(plan.base, RevisionIdentity("base"))
        XCTAssertEqual(plan.target, RevisionIdentity("target"))
    }

    func testCalleeSliceLandsBeforeItsCallerAgainstKindPriority() {
        let caller = Fixture.change(.modified, "caller", path: "A.swift", lines: 0 ... 2)
        let callee = Fixture.change(.added, "callee", path: "B.swift", lines: 0 ... 2)
        let report = Fixture.report(
            [Fixture.File("A.swift", [caller]), Fixture.File("B.swift", [callee])],
            concerns: [
                Fixture.concern("behavior", .behavioral, [callee]),
                Fixture.concern("format", .cosmetic, [caller])
            ],
            calls: [Fixture.Call(caller: caller, callee: callee, state: .added)]
        )

        let plan = FlowStackPlanner.plan(report)

        XCTAssertEqual(plan.slices.map(\.id), Fixture.ids("behavior", "format"))
        XCTAssertEqual(plan.edges, [FlowStackEdge(
            earlier: id("behavior"),
            later: id("format"),
            strength: .required,
            dependencies: [FlowStackDependency(prerequisite: id("callee"), dependent: id("caller"), reason: .call)],
            isHonored: true
        )])
    }

    func testCallToABodyOnlyChangeGroupsButOrdersNothing() {
        let callee = Fixture.change(.modified, "callee", path: "B.swift", lines: 0 ... 2, header: ["func", "(", ")"])

        for resolution in [nil, .direct, .receiver, .index] as [CallResolution?] {
            let plan = FlowStackPlanner.plan(callReport(to: callee, resolution: resolution))

            XCTAssertEqual(plan.slices.map(\.id), Fixture.ids("caller", "callee"), "\(String(describing: resolution))")
            XCTAssertTrue(plan.edges.isEmpty, "\(String(describing: resolution))")
        }
    }

    func testCallToAChangedDeclarationHeaderIsRequired() {
        let callee = Fixture.change(
            .modified,
            "callee",
            path: "B.swift",
            lines: 0 ... 2,
            header: ["func", "(", ")", "async"],
            oldHeader: ["func", "(", ")"]
        )

        for resolution in [nil, .direct, .receiver, .index] as [CallResolution?] {
            let plan = FlowStackPlanner.plan(callReport(to: callee, resolution: resolution))

            XCTAssertEqual(plan.slices.map(\.id), Fixture.ids("callee", "caller"), "\(String(describing: resolution))")
            XCTAssertEqual(plan.edges, [requiredCallEdge], "\(String(describing: resolution))")
        }
    }

    func testCallToAChangedParameterClauseIsRequired() {
        let callee = Fixture.change(
            .modified,
            "callee",
            path: "B.swift",
            lines: 0 ... 2,
            header: ["func", "(", ")"],
            parameters: "(count:)",
            oldParameters: "(_:)"
        )

        let plan = FlowStackPlanner.plan(callReport(to: callee, resolution: .receiver))

        XCTAssertEqual(plan.slices.map(\.id), Fixture.ids("callee", "caller"))
        XCTAssertEqual(plan.edges, [requiredCallEdge])
    }

    func testCallToARenamedOrMovedCalleeIsRequired() {
        let header = ["func", "(", ")"]
        let renamed = Fixture.change(.renamed, "callee", path: "B.swift", lines: 0 ... 2, header: header)
        let moved = Fixture.change(
            .moved,
            "callee",
            path: "B.swift",
            lines: 0 ... 2,
            oldPath: "C.swift",
            header: header
        )

        for callee in [renamed, moved] {
            let plan = FlowStackPlanner.plan(callReport(to: callee, resolution: .direct))

            XCTAssertEqual(plan.slices.map(\.id), Fixture.ids("callee", "caller"), "\(callee.kind)")
            XCTAssertEqual(plan.edges, [requiredCallEdge], "\(callee.kind)")
        }
    }

    func testCallResolvedByNameOrdersANewOrRenamedCallee() {
        // Either way the caller calls a name that only the target declares, so it cannot land first.
        let added = Fixture.change(.added, "callee", path: "B.swift", lines: 0 ... 2)
        let renamed = Fixture.change(.renamed, "callee", path: "B.swift", lines: 0 ... 2, header: ["func", "(", ")"])

        for callee in [added, renamed] {
            let plan = FlowStackPlanner.plan(callReport(to: callee, resolution: .name))

            XCTAssertEqual(plan.slices.map(\.id), Fixture.ids("callee", "caller"), "\(callee.kind)")
            XCTAssertEqual(plan.edges, [requiredCallEdge], "\(callee.kind)")
        }
    }

    func testCallResolvedByNameIsTooWeakToOrderACalleeThatBothSidesDeclare() {
        // A name matched alone may belong to another declaration, so a callee that keeps its name orders nothing,
        // even when its signature changes and a caller landing first would call it with the old one.
        let signature = Fixture.change(
            .modified,
            "callee",
            path: "B.swift",
            lines: 0 ... 2,
            header: ["func", "(", "x", ":", "Int", ")"],
            oldHeader: ["func", "(", ")"]
        )
        let headerless = Fixture.change(.modified, "callee", path: "B.swift", lines: 0 ... 2, header: [])
        let legacy = Fixture.change(.modified, "callee", path: "B.swift", lines: 0 ... 2)
        let moved = Fixture.change(.moved, "callee", path: "B.swift", lines: 0 ... 2, oldPath: "C.swift")
        let script = Fixture.change(.modified, "callee", path: "B.ts", lines: 0 ... 2, header: ["function", "(", ")"])

        for callee in [signature, headerless, legacy, moved, script] {
            let plan = FlowStackPlanner.plan(callReport(to: callee, resolution: .name))

            XCTAssertEqual(plan.slices.map(\.id), Fixture.ids("caller", "callee"), "\(callee.kind)")
            XCTAssertTrue(plan.edges.isEmpty, "\(callee.kind)")
        }
    }

    func testCallToADeclarationThatIsItsOwnBodyIsRequired() {
        // A protocol requirement or a subscript has no body field, so its header has no tokens, and a changed result
        // type, such as `-> Int?` becoming `-> Int`, shows only in the declaration itself.
        let requirement = Fixture.change(
            .modified,
            "callee",
            path: "B.swift",
            lines: 0 ... 0,
            header: [],
            entityKind: .method
        )
        let subscriptDeclaration = Fixture.change(
            .modified,
            "callee",
            path: "B.swift",
            lines: 0 ... 2,
            header: [],
            entityKind: .subscriptDeclaration
        )
        let oneSided = Fixture.change(
            .modified,
            "callee",
            path: "B.swift",
            lines: 0 ... 2,
            header: [],
            oldHeader: ["func", "(", ")"]
        )

        for callee in [requirement, subscriptDeclaration, oneSided] {
            for resolution in [nil, .direct, .receiver, .index] as [CallResolution?] {
                let plan = FlowStackPlanner.plan(callReport(to: callee, resolution: resolution))

                let label = "\(callee.new?.kind as Any) \(String(describing: resolution))"
                XCTAssertEqual(plan.slices.map(\.id), Fixture.ids("callee", "caller"), label)
                XCTAssertEqual(plan.edges, [requiredCallEdge], label)
            }
        }
    }

    func testCallToATypeScriptOrJavaScriptCalleeIsRequiredWhateverItsHeader() {
        // The header misses an inferred result type, and `export`, which sits outside the declaration.
        let inferred = Fixture.change(.modified, "callee", path: "B.ts", lines: 0 ... 2, header: ["function", "(", ")"])
        let interfaceMethod = Fixture.change(
            .modified,
            "callee",
            path: "B.ts",
            lines: 0 ... 0,
            header: [],
            entityKind: .method
        )
        let script = Fixture.change(.modified, "callee", path: "B.js", lines: 0 ... 2, header: ["function", "(", ")"])

        for callee in [inferred, interfaceMethod, script] {
            for resolution in [nil, .direct, .receiver, .index] as [CallResolution?] {
                let plan = FlowStackPlanner.plan(callReport(to: callee, resolution: resolution))

                let label = "\(callee.new?.path ?? "") \(String(describing: resolution))"
                XCTAssertEqual(plan.slices.map(\.id), Fixture.ids("callee", "caller"), label)
                XCTAssertEqual(plan.edges, [requiredCallEdge], label)
            }
        }
    }

    func testCallWithoutResolutionToACalleeWithoutHeaderIsRequired() {
        let legacy = Fixture.change(.modified, "callee", path: "B.swift", lines: 0 ... 2)
        let headed = Fixture.entity("callee", path: "B.swift", lines: 0 ... 2, header: ["func", "(", ")"])
        let headless = Fixture.entity("callee", path: "B.swift", lines: 0 ... 2)
        let baseOnly = EntityChange(kind: .modified, old: headed, new: headless, confidence: nil)
        let targetOnly = EntityChange(kind: .modified, old: headless, new: headed, confidence: nil)

        for callee in [legacy, baseOnly, targetOnly] {
            let plan = FlowStackPlanner.plan(callReport(to: callee, resolution: nil))

            XCTAssertEqual(plan.slices.map(\.id), Fixture.ids("callee", "caller"))
            XCTAssertEqual(plan.edges, [requiredCallEdge])
        }
    }

    func testCallerThatStopsCallingARemovedFunctionLandsFirst() {
        let removed = Fixture.change(.removed, "removed", path: "A.swift", lines: 0 ... 2)
        let former = Fixture.change(.modified, "former", path: "B.swift", lines: 0 ... 2)
        let kept = Fixture.change(.modified, "kept", path: "C.swift", lines: 0 ... 2)
        let report = Fixture.report(
            [Fixture.File("A.swift", [removed]), Fixture.File("B.swift", [former]), Fixture.File("C.swift", [kept])],
            concerns: [
                Fixture.concern("removal", .behavioral, [removed]),
                Fixture.concern("former", .behavioral, [former]),
                Fixture.concern("kept", .behavioral, [kept])
            ],
            calls: [
                Fixture.Call(caller: former, callee: removed, state: .removed),
                // A call that stops while its callee stays orders nothing.
                Fixture.Call(caller: removed, callee: kept, state: .removed)
            ]
        )

        let plan = FlowStackPlanner.plan(report)

        XCTAssertEqual(plan.slices.map(\.id), Fixture.ids("former", "removal", "kept"))
        XCTAssertEqual(plan.edges.map(\.dependencies), [[
            FlowStackDependency(prerequisite: id("former"), dependent: id("removed"), reason: .removedCall)
        ]])
    }

    func testReferencesArePreferredAndYieldToRequiredCalls() {
        let first = Fixture.change(.modified, "first", path: "A.swift", lines: 0 ... 2)
        let second = Fixture.change(.modified, "second", path: "B.swift", lines: 0 ... 2)
        let files = [Fixture.File("A.swift", [first]), Fixture.File("B.swift", [second])]
        let concerns = [
            Fixture.concern("one", .behavioral, [first], links: [Fixture.reference(first, second)]),
            Fixture.concern("two", .behavioral, [second])
        ]
        let reference = FlowStackDependency(prerequisite: id("second"), dependent: id("first"), reason: .reference)

        let preferred = FlowStackPlanner.plan(Fixture.report(files, concerns: concerns))
        XCTAssertEqual(preferred.slices.map(\.id), Fixture.ids("two", "one"))
        XCTAssertEqual(preferred.edges, [FlowStackEdge(
            earlier: id("two"), later: id("one"), strength: .preferred, dependencies: [reference], isHonored: true
        )])

        let required = FlowStackPlanner.plan(Fixture.report(
            files,
            concerns: concerns,
            calls: [Fixture.Call(caller: second, callee: first, state: .retained)]
        ))
        XCTAssertEqual(required.slices.map(\.id), Fixture.ids("one", "two"))
        XCTAssertEqual(required.edges, [
            FlowStackEdge(
                earlier: id("one"),
                later: id("two"),
                strength: .required,
                dependencies: [FlowStackDependency(prerequisite: id("first"), dependent: id("second"), reason: .call)],
                isHonored: true
            ),
            FlowStackEdge(
                earlier: id("two"), later: id("one"), strength: .preferred, dependencies: [reference], isHonored: false
            )
        ])
    }

    func testMemberUsesAreRequiredAndRoundTripAsJSON() throws {
        let member = FlowStackDependency(prerequisite: id("type"), dependent: id("user"), reason: .member)
        XCTAssertEqual(member.strength, .required)
        XCTAssertEqual(FlowStackDependencyReason.allCases, [.call, .removedCall, .reference, .member])
        let data = try JSONEncoder().encode(member)
        XCTAssertEqual(String(bytes: data, encoding: .utf8)?.contains(#""reason":"member""#), true)
        XCTAssertEqual(try JSONDecoder().decode(FlowStackDependency.self, from: data), member)
    }

    func testRequiredCycleCollapsesIntoOneSliceThatRecordsTheCycle() {
        let alpha = Fixture.change(.modified, "alpha", path: "A.swift", lines: 0 ... 2)
        let beta = Fixture.change(.modified, "beta", path: "B.swift", lines: 0 ... 2)
        let gamma = Fixture.change(.modified, "gamma", path: "C.swift", lines: 0 ... 2)
        let format = Fixture.change(.modified, "format", path: "D.swift", lines: 0 ... 2)
        let report = Fixture.report(
            [
                Fixture.File("A.swift", [alpha]), Fixture.File("B.swift", [beta]),
                Fixture.File("C.swift", [gamma]), Fixture.File("D.swift", [format])
            ],
            concerns: [
                Fixture.concern("gamma", .behavioral, [gamma]),
                Fixture.concern("beta", .refactoring, [beta]),
                Fixture.concern("alpha", .behavioral, [alpha]),
                Fixture.concern("format", .cosmetic, [format])
            ],
            calls: [
                Fixture.Call(caller: alpha, callee: beta),
                Fixture.Call(caller: beta, callee: alpha, state: .retained),
                Fixture.Call(caller: alpha, callee: gamma),
                Fixture.Call(caller: format, callee: alpha)
            ]
        )

        let plan = FlowStackPlanner.plan(report)

        let cycle = StableID(namespace: "stack-slice", components: ["alpha", "beta"])
        XCTAssertEqual(plan.slices.map(\.id), [id("gamma"), cycle, id("format")])
        let collapsed = plan.slices[1]
        XCTAssertEqual(collapsed.kind, .behavioral)
        XCTAssertEqual(collapsed.title, "alpha + beta")
        XCTAssertEqual(collapsed.concernIDs, Fixture.ids("alpha", "beta"))
        XCTAssertEqual(collapsed.members.map(\.id), Fixture.ids("alpha", "beta"))
        XCTAssertEqual(collapsed.files.map(\.path), ["A.swift", "B.swift"])
        XCTAssertEqual(collapsed.cycle, [
            FlowStackDependency(prerequisite: id("alpha"), dependent: id("beta"), reason: .call),
            FlowStackDependency(prerequisite: id("beta"), dependent: id("alpha"), reason: .call)
        ])
        XCTAssertTrue(plan.slices[0].cycle.isEmpty)
        XCTAssertEqual(plan.edges.map { [$0.earlier, $0.later] }, [[id("gamma"), cycle], [cycle, id("format")]])
        XCTAssertEqual(plan.edges.map(\.strength), [.required, .required])
    }

    func testReportWithoutConcernsPlansOneSlicePerFile() {
        let alpha = Fixture.change(.modified, "alpha", path: "A.swift", lines: 0 ... 2)
        let beta = Fixture.change(.added, "beta", path: "A.swift", lines: 4 ... 6)
        let gamma = Fixture.change(.removed, "gamma", path: "B.swift", lines: 0 ... 2)
        let unchanged = Fixture.change(.unchanged, "same", path: "C.swift", lines: 0 ... 2)
        let report = Fixture.report([
            Fixture.File("A.swift", [beta, alpha]),
            Fixture.File(oldPath: "B.swift", newPath: nil, [gamma]),
            Fixture.File(oldPath: "C.swift", newPath: "Moved/C.swift", [unchanged])
        ])

        let plan = FlowStackPlanner.plan(report)

        XCTAssertEqual(plan.slices.map(\.id), [
            StableID(namespace: "file-concern", components: ["A.swift"]),
            StableID(namespace: "file-concern", components: ["B.swift"]),
            StableID(namespace: "stack-file", components: ["Moved/C.swift"])
        ])
        XCTAssertEqual(plan.slices.map(\.title), [
            "Changes in `A.swift`", "Changes in `B.swift`", "Changes outside declarations in `Moved/C.swift`"
        ])
        XCTAssertEqual(
            plan.slices.map { $0.members.map(\.id) },
            [Fixture.ids("alpha", "beta"), Fixture.ids("gamma"), []]
        )
        XCTAssertEqual(plan.slices[2].concernIDs, [])
        XCTAssertEqual(plan.slices[1].files.map(\.oldPath), ["B.swift"])
        XCTAssertEqual(plan.slices[1].files.map(\.newPath), [nil])
        XCTAssertEqual(plan.slices[2].files.map(\.oldPath), ["C.swift"])
        XCTAssertEqual(plan.slices[2].files.map(\.path), ["Moved/C.swift"])
        XCTAssertTrue(plan.isFileAligned)
    }

    func testFileAlignmentListsFilesThatSeveralSlicesChange() {
        let alpha = Fixture.change(.modified, "alpha", path: "A.swift", lines: 0 ... 2)
        let beta = Fixture.change(.modified, "beta", path: "A.swift", lines: 4 ... 6)
        let gamma = Fixture.change(.modified, "gamma", path: "B.swift", lines: 0 ... 2)
        let report = Fixture.report(
            [Fixture.File("A.swift", [alpha, beta]), Fixture.File("B.swift", [gamma])],
            concerns: [
                Fixture.concern("one", .behavioral, [beta, gamma]),
                Fixture.concern("two", .cosmetic, [alpha])
            ]
        )

        let plan = FlowStackPlanner.plan(report, alignment: .files)

        XCTAssertFalse(plan.isFileAligned)
        XCTAssertEqual(plan.slices.map(\.id), Fixture.ids("two", "one"))
        XCTAssertEqual(
            plan.sharedFiles,
            [FlowStackFile(oldPath: "A.swift", newPath: "A.swift", sliceIDs: Fixture.ids("two", "one"))]
        )
        XCTAssertEqual(plan.slices.map { $0.files.map(\.path) }, [[], ["B.swift"]])
        XCTAssertTrue(plan.sharedHunks.isEmpty)
        XCTAssertTrue(plan.slices.allSatisfy(\.hunks.isEmpty))
        XCTAssertTrue(plan.diagnostics.isEmpty)
    }

    func testPlanIgnoresInputOrderAndRoundTripsAsJSON() throws {
        let changes = (0 ..< 6).map { Fixture.change(
            .modified,
            "e\($0)",
            path: "F\($0 % 3).swift",
            lines: $0 * 10 ... $0 * 10 + 5
        ) }
        let concerns = [
            Fixture.concern(
                "c0",
                .behavioral,
                [changes[0], changes[3]],
                links: [Fixture.reference(changes[0], changes[4])]
            ),
            Fixture.concern("c1", .behavioral, [changes[1]]),
            Fixture.concern("c2", .refactoring, [changes[2], changes[5]]),
            Fixture.concern("c3", .behavioral, [changes[4]])
        ]
        let calls = [
            Fixture.Call(caller: changes[1], callee: changes[2]),
            Fixture.Call(caller: changes[4], callee: changes[1]),
            Fixture.Call(caller: changes[1], callee: changes[4], state: .retained),
            Fixture.Call(caller: changes[3], callee: changes[5])
        ]
        func files(_ order: [Int]) -> [Fixture.File] {
            (0 ..< 3).map { file in
                Fixture.File("F\(file).swift", order.filter { $0 % 3 == file }.map { changes[$0] })
            }
        }
        let forward = Fixture.report(files([0, 1, 2, 3, 4, 5]), concerns: concerns, calls: calls)
        let backward = Fixture.report(
            files([5, 4, 3, 2, 1, 0]).reversed(),
            concerns: concerns.reversed(),
            calls: calls.reversed()
        )

        for alignment in FlowStackAlignment.allCases {
            let plan = FlowStackPlanner.plan(forward, alignment: alignment)
            XCTAssertEqual(plan, FlowStackPlanner.plan(backward, alignment: alignment))
            let data = try JSONEncoder().encode(plan)
            XCTAssertEqual(try JSONDecoder().decode(FlowStackPlan.self, from: data), plan)
        }
        let plan = FlowStackPlanner.plan(forward)
        XCTAssertEqual(plan.slices.count, 3)
        XCTAssertEqual(plan.slices.map(\.concernIDs), [[id("c2")], [id("c1"), id("c3")], [id("c0")]])
    }

    /// A report in which a body change in file `A`, with the callee's extension, keeps calling `callee`, each in a
    /// behavioral concern of its own name. Without an edge the caller's slice lands first, by path.
    private func callReport(to callee: EntityChange, resolution: CallResolution?) -> RevisionFlowDeltaReport {
        let calleePath = callee.new?.path ?? callee.old?.path ?? "B.swift"
        let callerPath = "A." + (calleePath.split(separator: ".").last ?? "swift")
        let caller = Fixture.change(.modified, "caller", path: callerPath, lines: 0 ... 2, header: ["func", "(", ")"])
        return Fixture.report(
            [Fixture.File(callerPath, [caller]), Fixture.File(calleePath, [callee])],
            concerns: [
                Fixture.concern("caller", .behavioral, [caller]),
                Fixture.concern("callee", .behavioral, [callee])
            ],
            calls: [Fixture.Call(caller: caller, callee: callee, state: .retained, resolution: resolution)]
        )
    }

    /// The edge that lands the `callee` slice of `callReport` before the `caller` slice.
    private var requiredCallEdge: FlowStackEdge {
        FlowStackEdge(
            earlier: id("callee"),
            later: id("caller"),
            strength: .required,
            dependencies: [FlowStackDependency(prerequisite: id("callee"), dependent: id("caller"), reason: .call)],
            isHonored: true
        )
    }
}
