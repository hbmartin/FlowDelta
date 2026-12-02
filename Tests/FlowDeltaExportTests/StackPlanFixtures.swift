import FlowDeltaCore

/// Stack plans built directly from the plan model, for the renderer tests.
enum StackPlanFixture {
    static func id(_ value: String) -> StableID {
        StableID(rawValue: value)
    }

    static func member(_ name: String, _ path: String, _ change: EntityChangeKind, line: Int) -> FlowStackMember {
        FlowStackMember(id: id(name), qualifiedName: "\(name)()", path: path, change: change, line: line)
    }

    static func file(_ oldPath: String?, _ newPath: String?, _ slices: String...) -> FlowStackFile {
        FlowStackFile(oldPath: oldPath, newPath: newPath, sliceIDs: slices.map(id))
    }

    static func hunk(_ path: String, _ old: (Int, Int), _ new: (Int, Int), _ slices: String...) -> FlowStackHunk {
        FlowStackHunk(
            path: path,
            oldLines: DiffLineSpan(start: old.0, count: old.1),
            newLines: DiffLineSpan(start: new.0, count: new.1),
            sliceIDs: slices.map(id)
        )
    }

    struct Slice {
        var name: String
        var kind: FlowConcernKind = .behavioral
        var title: String
        var members: [FlowStackMember] = []
        var files: [FlowStackFile] = []
        var hunks: [FlowStackHunk] = []
        var cycle: [FlowStackDependency] = []

        var value: FlowStackSlice {
            FlowStackSlice(
                id: StackPlanFixture.id(name),
                kind: kind,
                title: title,
                concernIDs: [StackPlanFixture.id(name)],
                members: members,
                files: files,
                hunks: hunks,
                cycle: cycle
            )
        }
    }

    static func dependency(
        _ prerequisite: String,
        _ dependent: String,
        _ reason: FlowStackDependencyReason
    ) -> FlowStackDependency {
        FlowStackDependency(prerequisite: id(prerequisite), dependent: id(dependent), reason: reason)
    }

    static func edge(
        _ earlier: String,
        _ later: String,
        _ strength: FlowStackEdgeStrength,
        _ dependencies: [FlowStackDependency],
        isHonored: Bool = true
    ) -> FlowStackEdge {
        FlowStackEdge(
            earlier: id(earlier),
            later: id(later),
            strength: strength,
            dependencies: dependencies,
            isHonored: isHonored
        )
    }

    static func plan(
        _ slices: [Slice],
        alignment: FlowStackAlignment = .files,
        edges: [FlowStackEdge] = [],
        sharedFiles: [FlowStackFile] = [],
        sharedHunks: [FlowStackHunk] = [],
        diagnostics: [FlowStackDiagnostic] = []
    ) -> FlowStackPlan {
        FlowStackPlan(
            base: RevisionIdentity("base"),
            target: RevisionIdentity("target"),
            alignment: alignment,
            slices: slices.map(\.value),
            edges: edges,
            sharedFiles: sharedFiles,
            sharedHunks: sharedHunks,
            diagnostics: diagnostics
        )
    }

    /// Three slices with a collapsed cycle, a broken preferred edge, a shared file with hunks, and a diagnostic.
    static func mixedPlan() -> FlowStackPlan {
        let format = Slice(
            name: "format",
            kind: .cosmetic,
            title: "Formatting and cosmetic changes",
            members: [member("format", "Q.swift", .modified, line: 0)],
            files: [file("Q.swift", "Q.swift", "format")]
        )
        let cycle = Slice(
            name: "cycle",
            title: "alpha + beta",
            members: [member("alpha", "A.swift", .modified, line: 0), member("beta", "B.swift", .added, line: 4)],
            files: [file(nil, "B.swift", "cycle")],
            hunks: [hunk("A.swift", (2, 1), (2, 1), "cycle")],
            cycle: [dependency("alpha", "beta", .call), dependency("beta", "alpha", .call)]
        )
        let late = Slice(
            name: "late",
            title: "`late`",
            members: [member("late", "C.swift", .removed, line: 9)],
            files: [file("C.swift", nil, "late"), file("D.swift", "New/D.swift", "late")],
            hunks: [hunk("A.swift", (13, 0), (13, 2), "late")]
        )
        return plan(
            [format, cycle, late],
            alignment: .mixed,
            edges: [
                edge("format", "cycle", .required, [dependency("format", "alpha", .call)]),
                edge("cycle", "late", .required, [dependency("alpha", "late", .removedCall)]),
                edge("late", "cycle", .preferred, [dependency("late", "beta", .reference)], isHonored: false)
            ],
            sharedFiles: [file("A.swift", "A.swift", "cycle", "late")],
            sharedHunks: [hunk("A.swift", (7, 1), (7, 1), "cycle", "late")],
            diagnostics: [FlowStackDiagnostic(
                code: .malformedUnifiedDiff,
                path: "E.swift",
                message: "The unified diff of `E.swift` does not parse, so its whole change is one hunk."
            )]
        )
    }

    /// Two file-aligned slices: a modified file, then a removed file and a renamed one.
    static func alignedPlan(
        paths: (String, String) = ("Q.swift", "C.swift"),
        lateTitle: String = "`late`"
    ) -> FlowStackPlan {
        plan([
            Slice(
                name: "format",
                kind: .cosmetic,
                title: "Formatting and cosmetic changes",
                members: [member("format", paths.0, .modified, line: 0)],
                files: [file(paths.0, paths.0, "format")]
            ),
            Slice(
                name: "late",
                title: lateTitle,
                members: [member("late", paths.1, .removed, line: 9)],
                files: [file(paths.1, nil, "late"), file("D.swift", "New/D.swift", "late")]
            )
        ])
    }
}
