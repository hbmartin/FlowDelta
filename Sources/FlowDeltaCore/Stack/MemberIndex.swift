/// The members and types that a revision's analyzed files declare on each side, unchanged entities included, and a
/// `MemberReader` for each side of each file: what member references and call resolution classify receivers and
/// look up declaring types with.
///
/// A type's members are the declarations in its own body and its method entities, as `MemberReferences` describes.
/// A function declared inside another callable declares no member.
package struct MemberIndex: Sendable {
    /// A side of the revision.
    package enum Side: Hashable, Sendable {
        case base, target
    }

    /// The types, Swift type aliases and callable result types that the analyzed files declare on either side.
    package let typeNames: MemberTypeNames
    /// The types that declare each member in the base and the target.
    private let base: Declarations
    private let target: Declarations
    /// Each file's readers, in file order.
    private let readers: [FileReaders]
    /// The first file with each path on each side, as an index into `readers`.
    private let fileByPath: [Side: [String: Int]]

    private struct FileReaders {
        let base: MemberReader
        let target: MemberReader
    }

    /// The types that declare each member on one side, by family: all of them, and those outside test paths.
    private struct Declarations {
        private var all: [MemberFamily: [String: Set<String>]] = [:]
        private var production: [MemberFamily: [String: Set<String>]] = [:]

        mutating func insert(_ container: String, declaring member: String, family: MemberFamily, isTest: Bool) {
            all[family, default: [:]][member, default: []].insert(container)
            if !isTest {
                production[family, default: [:]][member, default: []].insert(container)
            }
        }

        func containers(declaring member: String, family: MemberFamily, includingTests: Bool) -> Set<String> {
            (includingTests ? all : production)[family]?[member] ?? []
        }
    }

    /// Indexes the files' snapshots and entity changes; it reads neither function deltas nor diagnostics, so a file
    /// built with `functionDeltas: []` indexes the same.
    package init(files: [FileFlowDelta]) {
        var names = MemberTypeNames(files: files)
        var declaredBase = Declarations()
        var declaredTarget = Declarations()
        for file in files {
            Self.declare(file.entityChanges.compactMap(\.old), into: &declaredBase, typeNames: &names)
            Self.declare(file.entityChanges.compactMap(\.new), into: &declaredTarget, typeNames: &names)
        }
        var fileReaders: [FileReaders] = []
        var paths: [Side: [String: Int]] = [:]
        for (position, file) in files.enumerated() {
            let olds = file.entityChanges.compactMap(\.old)
            let news = file.entityChanges.compactMap(\.new)
            fileReaders.append(FileReaders(
                base: MemberReader(entities: olds, snapshot: file.comparison.old, typeNames: names),
                target: MemberReader(entities: news, snapshot: file.comparison.new, typeNames: names)
            ))
            let sides: [(Side, SourceSnapshot?, [SourceEntity])] = [
                (.base, file.comparison.old, olds), (.target, file.comparison.new, news)
            ]
            for (side, snapshot, entities) in sides {
                for path in (snapshot.map { [$0.path] } ?? []) + entities.map(\.path) where paths[side]?[path] == nil {
                    paths[side, default: [:]][path] = position
                }
            }
        }
        typeNames = names
        base = declaredBase
        target = declaredTarget
        readers = fileReaders
        fileByPath = paths
    }

    // MARK: Readers

    /// The reader of one side of the file at `position` in the files the index was built from.
    func reader(ofFileAt position: Int, side: Side) -> MemberReader {
        side == .base ? readers[position].base : readers[position].target
    }

    /// The reader of the first analyzed file with the path on the side, or nil when no file has it.
    package func reader(forPath path: String, side: Side) -> MemberReader? {
        fileByPath[side]?[path].map { reader(ofFileAt: $0, side: side) }
    }

    /// The members an entity of one side reads, with the receiver of each name after `.` or `?.` by its token's
    /// UTF-16 offset, or nil when no analyzed file of the side has the entity's path or its language is unknown.
    ///
    /// It reads the entity's whole body, so a caller that looks up many names in one entity reads it once.
    package func reads(of entity: SourceEntity, side: Side) -> MemberReads? {
        guard let language = SourceLanguage(path: entity.path) else { return nil }
        return reader(forPath: entity.path, side: side)?.reads(of: entity, language: language)
    }

    /// The modules and packages that the side of the file with the path imports, by the names its code uses for
    /// them: a Go package's alias or last path component, a Python module's alias or first component, a script
    /// import's local names, or a Swift module's name. Empty when no analyzed file has the path.
    package func imports(ofPath path: String, side: Side) -> Set<String> {
        reader(forPath: path, side: side)?.imports ?? []
    }

    // MARK: Declarations

    /// The types of the family that declare a member of the name on the side. Without `includingTests`, only the
    /// declarations outside test paths (`SourcePathRole.isTest`) count, as for a reader outside test paths.
    package func containers(
        declaring member: String,
        family: MemberFamily,
        side: Side,
        includingTests: Bool = true
    ) -> Set<String> {
        (side == .base ? base : target).containers(declaring: member, family: family, includingTests: includingTests)
    }

    /// The types of the family that declare a member of the name on either side. Without `includingTests`, only the
    /// declarations outside test paths count.
    package func containers(
        declaring member: String,
        family: MemberFamily,
        includingTests: Bool = true
    ) -> Set<String> {
        containers(declaring: member, family: family, side: .base, includingTests: includingTests)
            .union(containers(declaring: member, family: family, side: .target, includingTests: includingTests))
    }

    /// Whether a member's name is one that standard collections, strings, results, loggers and views share, so that
    /// a read or a call through an untyped receiver says nothing about the type: one of
    /// `MemberReferences.commonNames`, compared case-insensitively.
    package static func isCommon(_ member: String) -> Bool {
        MemberReferences.commonNames.contains(member.lowercased())
    }

    /// The only type that declares the member on either side, when only the side a use reads declares it: a member
    /// new by name for a read that starts, or gone by name for one that stops. Without `includingTests`, only the
    /// declarations outside test paths count.
    func soleContainer(of member: String, family: MemberFamily, isGone: Bool, includingTests: Bool) -> String? {
        let before = containers(declaring: member, family: family, side: .base, includingTests: includingTests)
        let after = containers(declaring: member, family: family, side: .target, includingTests: includingTests)
        let (present, absent) = isGone ? (before, after) : (after, before)
        guard absent.isEmpty, present.count == 1 else { return nil }
        return present.first
    }

    private static func declare(
        _ entities: [SourceEntity],
        into declared: inout Declarations,
        typeNames: inout MemberTypeNames
    ) {
        var isTestPath: [String: Bool] = [:]
        for entity in entities {
            guard let language = SourceLanguage(path: entity.path) else { continue }
            let family = MemberFamily(language)
            if let type = MemberDeclarations.ownType(of: entity) {
                typeNames.insert(type, family: family)
            }
            if let result = MemberDeclarations.resultType(of: entity, language: language) {
                typeNames.insert(result: result, of: entity.name, family: family)
            }
            guard let container = MemberDeclarations.container(of: entity),
                  !MemberDeclarations.isLocal(entity, in: entities)
            else { continue }
            var names = Set(MemberDeclarations.declarations(in: entity, language: language, entities: entities).keys)
            if let method = MemberDeclarations.methodName(of: entity) {
                names.insert(method)
            }
            let isTest = isTestPath[entity.path] ?? SourcePathRole.isTest(entity.path)
            isTestPath[entity.path] = isTest
            for name in names {
                declared.insert(container, declaring: name, family: family, isTest: isTest)
            }
        }
    }
}
