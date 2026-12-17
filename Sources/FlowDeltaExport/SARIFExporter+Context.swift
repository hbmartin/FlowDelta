import FlowDeltaCore

/// What a SARIF export needs to know about the whole report while writing one result: which same-named
/// declarations a file has, which base files the target keeps, and which declarations enclose a removed one.
///
/// A file is its path's bytes, as git has it, so the files at two spellings of a path, with an accent composed two
/// ways, share none of these.
struct SARIFContext {
    /// A file and a qualified name in it.
    private struct Name: Hashable {
        let path: ExactPath
        let qualifiedName: String
    }

    /// Each declaration's ordinal among the declarations of its file with its qualified name, by `side|id`.
    private let ordinals: [String: Int]
    /// The target path of each base file the target keeps.
    private let targetPaths: [ExactPath: String]
    /// The entity changes with both sides, by base path.
    private let survivorsByBasePath: [ExactPath: [EntityChange]]

    init(report: RevisionFlowDeltaReport) {
        var keysByName: [Name: [(order: (Int, Int, String), key: String)]] = [:]
        var survivorsByBasePath: [ExactPath: [EntityChange]] = [:]
        for change in report.entityChanges {
            guard let (side, entity) = Self.declaration(of: change) else { continue }
            let order = (side == .target ? 0 : 1, entity.range.start.utf16Offset, entity.id.rawValue)
            keysByName[Name(path: ExactPath(entity.path), qualifiedName: entity.qualifiedName), default: []]
                .append((order, Self.key(of: entity, on: side)))
            if let old = change.old, change.new != nil {
                survivorsByBasePath[ExactPath(old.path), default: []].append(change)
            }
        }
        var ordinals: [String: Int] = [:]
        for declarations in keysByName.values {
            for (ordinal, declaration) in declarations.sorted(by: { $0.order < $1.order }).enumerated() {
                ordinals[declaration.key] = ordinal
            }
        }
        self.ordinals = ordinals
        self.survivorsByBasePath = survivorsByBasePath
        var targetPaths: [ExactPath: String] = [:]
        for file in report.files {
            if let old = file.comparison.old?.path, let new = file.comparison.new?.path {
                targetPaths[ExactPath(old)] = new
            }
        }
        self.targetPaths = targetPaths
    }

    /// The change's declaration as the target has it, or as the base had it when the target has none.
    static func declaration(of change: EntityChange) -> (side: RevisionSide, entity: SourceEntity)? {
        if let new = change.new {
            return (.target, new)
        }
        return change.old.map { (.base, $0) }
    }

    /// The position of `entity`, read on `side`, among the report's declarations of its file and qualified name:
    /// target declarations in source order, then base-only ones. 0 when it is the first or the report lacks it.
    func ordinal(of entity: SourceEntity, on side: RevisionSide) -> Int {
        ordinals[Self.key(of: entity, on: side)] ?? 0
    }

    /// The target path of the base file `path`, or nil when the target deleted it or the report does not list it.
    func targetPath(ofBasePath path: String) -> String? {
        targetPaths[ExactPath(path)]
    }

    /// The innermost target declaration of a base declaration that encloses `entity`, a base declaration the
    /// target removed, such as the type a removed method was in.
    func enclosingTarget(of entity: SourceEntity) -> SourceEntity? {
        let range = entity.range
        var innermost: (size: Int, id: String, entity: SourceEntity)?
        for change in survivorsByBasePath[ExactPath(entity.path), default: []] {
            guard let old = change.old, let new = change.new, old.range != range,
                  old.range.start <= range.start, range.end <= old.range.end
            else { continue }
            let size = old.range.end.utf16Offset - old.range.start.utf16Offset
            if innermost.map({ (size, old.id.rawValue) < ($0.size, $0.id) }) ?? true {
                innermost = (size, old.id.rawValue, new)
            }
        }
        return innermost?.entity
    }

    private static func key(of entity: SourceEntity, on side: RevisionSide) -> String {
        side.rawValue + "|" + entity.id.rawValue
    }
}
