/// How a stack plan divides changed files between slices.
public enum FlowStackAlignment: String, Codable, CaseIterable, Sendable {
    /// Whole files only. A file that two slices change is listed as shared, and the plan is not file-aligned.
    case files
    /// Every file's hunks, each assigned to the slices whose entities it touches.
    case hunks
    /// Whole files where one slice changes the file, and hunks for files that several slices change.
    case mixed
}

/// How strongly one slice should land before another.
public enum FlowStackEdgeStrength: String, Codable, CaseIterable, Sendable {
    /// The later slice does not build without the earlier one.
    case required
    /// The later slice reads more easily after the earlier one.
    case preferred
}

/// Why one changed entity should land before another.
public enum FlowStackDependencyReason: String, Codable, CaseIterable, Sendable {
    /// The dependent calls the prerequisite in the target, and needs its change: the prerequisite is new or renamed,
    /// or, unless the call graph matched the call only by the prerequisite's name, it moved or its interface may have
    /// changed. A call to a callee whose body alone changed is not a dependency.
    case call
    /// The prerequisite stops calling the dependent, which the target removes.
    case removedCall
    /// The dependent's new body names the prerequisite.
    case reference
    /// One adds, changes or removes a member, such as a property, method or case, that the other's body starts or
    /// stops using. The one that adds or changes it is the prerequisite; when it removes the member, the one that
    /// stops using it is.
    case member
}

/// One changed entity that should land before another.
public struct FlowStackDependency: Codable, Hashable, Sendable {
    /// The entity that lands first.
    public let prerequisite: StableID
    /// The entity that needs it.
    public let dependent: StableID
    public let reason: FlowStackDependencyReason

    public init(prerequisite: StableID, dependent: StableID, reason: FlowStackDependencyReason) {
        self.prerequisite = prerequisite
        self.dependent = dependent
        self.reason = reason
    }

    /// Calls, stopped calls and member uses are required; references are preferred.
    public var strength: FlowStackEdgeStrength {
        reason == .reference ? .preferred : .required
    }
}

/// An ordering between two slices and the entity dependencies behind it.
public struct FlowStackEdge: Codable, Hashable, Sendable {
    /// The slice that should land first.
    public let earlier: StableID
    /// The slice that should land after it.
    public let later: StableID
    /// Required when any dependency is required.
    public let strength: FlowStackEdgeStrength
    /// The entity dependencies, sorted by prerequisite, dependent and reason.
    public let dependencies: [FlowStackDependency]
    /// Whether the plan lands `earlier` first. Always true for a required edge; false for a preferred edge the plan
    /// had to break to keep the required order.
    public let isHonored: Bool

    public init(
        earlier: StableID,
        later: StableID,
        strength: FlowStackEdgeStrength,
        dependencies: [FlowStackDependency],
        isHonored: Bool
    ) {
        self.earlier = earlier
        self.later = later
        self.strength = strength
        self.dependencies = dependencies
        self.isHonored = isHonored
    }
}

/// A changed entity in a slice.
public struct FlowStackMember: Codable, Hashable, Sendable, Identifiable {
    /// The entity's ID (`EntityChange.entityID`).
    public let id: StableID
    public let qualifiedName: String
    /// The path on the target side, or on the base side for a removal.
    public let path: String
    public let change: EntityChangeKind
    /// The zero-based first line on the target side, or on the base side for a removal.
    public let line: Int

    public init(id: StableID, qualifiedName: String, path: String, change: EntityChangeKind, line: Int) {
        self.id = id
        self.qualifiedName = qualifiedName
        self.path = path
        self.change = change
        self.line = line
    }
}

/// A changed file and the slices that change it.
public struct FlowStackFile: Codable, Hashable, Sendable {
    /// The path on the base side, or nil for an added file.
    public let oldPath: String?
    /// The path on the target side, or nil for a removed file.
    public let newPath: String?
    /// The slices with a change in the file, in landing order.
    public let sliceIDs: [StableID]

    public init(oldPath: String?, newPath: String?, sliceIDs: [StableID]) {
        precondition(oldPath != nil || newPath != nil)
        self.oldPath = oldPath
        self.newPath = newPath
        self.sliceIDs = sliceIDs
    }

    /// The target path, or the base path for a removed file.
    public var path: String {
        newPath ?? oldPath ?? ""
    }
}

/// A unified-diff hunk and the slices whose entities it touches.
public struct FlowStackHunk: Codable, Hashable, Sendable {
    /// The file's target path, or its base path for a removed file.
    public let path: String
    /// One-based, as in the hunk header.
    public let oldLines: DiffLineSpan
    /// One-based, as in the hunk header.
    public let newLines: DiffLineSpan
    /// The slices the hunk belongs to, in landing order. Two or more for a shared hunk.
    public let sliceIDs: [StableID]

    public init(path: String, oldLines: DiffLineSpan, newLines: DiffLineSpan, sliceIDs: [StableID]) {
        self.path = path
        self.oldLines = oldLines
        self.newLines = newLines
        self.sliceIDs = sliceIDs
    }

    /// The hunk header, such as `@@ -3,2 +3,4 @@`.
    public var header: String {
        "@@ -\(oldLines.start),\(oldLines.count) +\(newLines.start),\(newLines.count) @@"
    }
}

/// One branch of a stack: the changes of one concern, or of several concerns whose calls form a cycle.
public struct FlowStackSlice: Codable, Hashable, Sendable, Identifiable {
    /// The ID of the slice's concern, or of its file when it holds a file without changed entities. A slice of
    /// several concerns derives its ID from their sorted IDs.
    public let id: StableID
    /// The most significant kind of its concerns.
    public let kind: FlowConcernKind
    public let title: String
    /// The concerns the slice holds, in source order. Empty for a slice that holds a file without changed entities.
    public let concernIDs: [StableID]
    /// The changed entities, in path and source order.
    public let members: [FlowStackMember]
    /// The files whose whole change belongs to this slice, in path order.
    public let files: [FlowStackFile]
    /// Hunks that belong only to this slice, in path and line order: every file's hunks with `.hunks` alignment, and
    /// the hunks of shared files with `.mixed` alignment.
    public let hunks: [FlowStackHunk]
    /// The required dependencies between the slice's concerns that closed a cycle, so the concerns could not land
    /// apart. Empty unless the slice holds two or more concerns.
    public let cycle: [FlowStackDependency]
    /// `true` when the slice holds a file whose analysis failed, so what its change does is unknown: no dependency
    /// orders it, and its `kind` is `.behavioral` only because the change can change behavior. Absent otherwise.
    public let isUnanalyzed: Bool?

    public init(
        id: StableID,
        kind: FlowConcernKind,
        title: String,
        concernIDs: [StableID],
        members: [FlowStackMember],
        files: [FlowStackFile],
        hunks: [FlowStackHunk],
        cycle: [FlowStackDependency],
        isUnanalyzed: Bool? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.concernIDs = concernIDs
        self.members = members
        self.files = files
        self.hunks = hunks
        self.cycle = cycle
        self.isUnanalyzed = isUnanalyzed
    }
}

/// A problem that limited a stack plan's hunk alignment.
public struct FlowStackDiagnostic: Codable, Hashable, Sendable {
    public enum Code: String, Codable, CaseIterable, Sendable {
        /// The file comparison has no unified diff, so the whole file is one hunk.
        case missingUnifiedDiff
        /// The file's unified diff does not parse, so the whole file is one hunk.
        case malformedUnifiedDiff
    }

    public let code: Code
    public let path: String
    public let message: String

    public init(code: Code, path: String, message: String) {
        self.code = code
        self.path = path
        self.message = message
    }
}

/// An order in which to land a revision's concerns as a stack of branches, bottom first.
public struct FlowStackPlan: Codable, Hashable, Sendable {
    public let base: RevisionIdentity
    public let target: RevisionIdentity
    public let alignment: FlowStackAlignment
    /// The slices in landing order: the first is the bottom of the stack.
    public let slices: [FlowStackSlice]
    /// Orderings between slices, by the landing position of `earlier`, then of `later`.
    public let edges: [FlowStackEdge]
    /// Files that two or more slices change, in path order.
    public let sharedFiles: [FlowStackFile]
    /// Hunks that touch two or more slices, in path and line order. Empty with `.files` alignment.
    public let sharedHunks: [FlowStackHunk]
    /// Whether every changed file belongs to exactly one slice, so each slice can take whole files.
    public let isFileAligned: Bool
    public let diagnostics: [FlowStackDiagnostic]

    public init(
        base: RevisionIdentity,
        target: RevisionIdentity,
        alignment: FlowStackAlignment,
        slices: [FlowStackSlice],
        edges: [FlowStackEdge],
        sharedFiles: [FlowStackFile],
        sharedHunks: [FlowStackHunk],
        diagnostics: [FlowStackDiagnostic]
    ) {
        self.base = base
        self.target = target
        self.alignment = alignment
        self.slices = slices
        self.edges = edges
        self.sharedFiles = sharedFiles
        self.sharedHunks = sharedHunks
        isFileAligned = sharedFiles.isEmpty
        self.diagnostics = diagnostics
    }
}

extension FlowConcernKind {
    /// Landing priority: cosmetic slices first, then refactorings, then behavior.
    var stackRank: Int {
        switch self {
        case .cosmetic: 0
        case .refactoring: 1
        case .behavioral: 2
        }
    }
}
