/// The members and types that a revision's analyzed files declare on each side, unchanged entities included, and a
/// `MemberReader` for each side of each file: what member references and call resolution classify receivers and
/// look up declaring types with.
///
/// A type's members are the declarations in its own body and its method entities, as `MemberReferences` describes.
/// A function declared inside another callable declares no member.
///
/// Types are known by their full paths (`typePath(of:)`), such as `["FeatureA", "State"]`, so that types which share a
/// last name stay apart; `resolve(type:in:)` says which one a name means where a reader is, and `canSee(type:in:from:)`
/// whether a reader can name a TypeScript, JavaScript, Python or Go type that several files declare.
package struct MemberIndex: Sendable {
    /// A side of the revision.
    package enum Side: Hashable, Sendable {
        case base, target
    }

    /// The types, Swift type aliases and callable result types that the analyzed files declare on either side.
    package let typeNames: MemberTypeNames
    /// What the base and the target declare.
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

    /// What one side declares, by family: all of it, and what test paths do not declare.
    private struct Declarations {
        private var all = MemberDeclarationTables()
        private var production = MemberDeclarationTables()

        func tables(includingTests: Bool) -> MemberDeclarationTables {
            includingTests ? all : production
        }

        mutating func insert(type path: [String], unit: String, family: MemberFamily, isTest: Bool) {
            guard let last = path.last else { return }
            all.types[family, default: [:]][last, default: []].insert(path)
            all.units[family, default: [:]][path, default: []].insert(unit)
            if !isTest {
                production.types[family, default: [:]][last, default: []].insert(path)
                production.units[family, default: [:]][path, default: []].insert(unit)
            }
        }

        mutating func insert(member: String, of type: [String], family: MemberFamily, isTest: Bool) {
            all.members[family, default: [:]][member, default: []].insert(type)
            if !isTest {
                production.members[family, default: [:]][member, default: []].insert(type)
            }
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

    /// The last names of the types of the family that declare a member of the name on the side. Without
    /// `includingTests`, only the declarations outside test paths (`SourcePathRole.isTest`) count, as for a reader
    /// outside test paths. Types that share a last name count once; `typePaths(declaring:family:side:includingTests:)`
    /// tells them apart.
    package func containers(
        declaring member: String,
        family: MemberFamily,
        side: Side,
        includingTests: Bool = true
    ) -> Set<String> {
        Set(typePaths(declaring: member, family: family, side: side, includingTests: includingTests).compactMap(\.last))
    }

    /// The last names of the types of the family that declare a member of the name on either side. Without
    /// `includingTests`, only the declarations outside test paths count.
    package func containers(
        declaring member: String,
        family: MemberFamily,
        includingTests: Bool = true
    ) -> Set<String> {
        Set(typePaths(declaring: member, family: family, includingTests: includingTests).compactMap(\.last))
    }

    /// The full paths of the types of the family that declare a member of the name on the side.
    package func typePaths(
        declaring member: String,
        family: MemberFamily,
        side: Side,
        includingTests: Bool = true
    ) -> Set<[String]> {
        declarations(side).tables(includingTests: includingTests).members[family]?[member] ?? []
    }

    /// The full paths of the types of the family that declare a member of the name on either side.
    package func typePaths(
        declaring member: String,
        family: MemberFamily,
        includingTests: Bool = true
    ) -> Set<[String]> {
        typePaths(declaring: member, family: family, side: .base, includingTests: includingTests)
            .union(typePaths(declaring: member, family: family, side: .target, includingTests: includingTests))
    }

    /// Whether a member's name is one that standard collections, strings, results, loggers and views share, so that
    /// a read or a call through an untyped receiver says nothing about the type: one of
    /// `MemberReferences.commonNames`, compared case-insensitively.
    package static func isCommon(_ member: String) -> Bool {
        MemberReferences.commonNames.contains(member.lowercased())
    }

    /// The full path of the only type that declares the member on either side, when only the side a use reads
    /// declares it: a member new by name for a read that starts, or gone by name for one that stops. A reader outside
    /// test paths counts only the declarations outside them.
    func soleType(of member: String, isGone: Bool, in scope: MemberScope) -> [String]? {
        let before = typePaths(declaring: member, family: scope.family, side: .base, includingTests: scope.isTest)
        let after = typePaths(declaring: member, family: scope.family, side: .target, includingTests: scope.isTest)
        let (present, absent) = isGone ? (before, after) : (after, before)
        guard absent.isEmpty, present.count == 1 else { return nil }
        return present.first
    }

    // MARK: Types

    /// The full path of the type an entity is or is declared in, outermost name first, with dotted names such as an
    /// `extension Outer.Inner`'s split into their parts; empty for an entity in no type. It is the same for a type,
    /// its extensions and their members: `["Outer", "Inner"]`.
    package static func typePath(of entity: SourceEntity) -> [String] {
        let outer = entity.resolvedContainerPath.flatMap { $0.split(separator: ".").map(String.init) }
        guard entity.kind == .type || entity.kind == .typeExtension else { return outer }
        return outer + entity.name.split(separator: ".").map(String.init)
    }

    /// The full path of the type that a type name, such as `State` or `Outer.Inner`, means where the scope is: the
    /// first type of the name nested in the scope's type or in a type around it, from the innermost out, then a
    /// top-level type of the name, and otherwise the only type the analyzed files of the scope's side and family
    /// declare by that name. Nil when they declare none or several. A reader outside test paths ignores the types
    /// that only test paths declare.
    package func resolve(type name: String, in scope: MemberScope) -> [String]? {
        let parts = name.split(separator: ".").map(String.init)
        guard let last = parts.last else { return nil }
        let known = declarations(scope.side).tables(includingTests: scope.isTest).types[scope.family]?[last] ?? []
        for depth in stride(from: scope.typePath.count, through: 0, by: -1) {
            let path = Array(scope.typePath.prefix(depth)) + parts
            if known.contains(path) {
                return path
            }
        }
        let named = known.filter { $0.count >= parts.count && Array($0.suffix(parts.count)) == parts }
        return named.count == 1 ? named.first : nil
    }

    /// Whether the scope can name the type at the path as the one that the file at `path` declares or extends. A
    /// Swift module's types share one namespace, and so do those of a type path that only one file declares; a
    /// TypeScript, JavaScript or Python type that several files declare is the reader's own when its file declares
    /// one, and otherwise one in a file whose module the reader's file imports; a Go type that several package
    /// directories declare is the one in the reader's package. A reader outside test paths ignores test paths.
    package func canSee(type typePath: [String], in path: String, from scope: MemberScope) -> Bool {
        guard scope.family != .swift else { return true }
        let units = declarations(scope.side).tables(includingTests: scope.isTest).units[scope.family]?[typePath] ?? []
        let unit = Self.unit(of: path, family: scope.family)
        let own = Self.unit(of: scope.path, family: scope.family)
        guard units.count > 1, unit != own else { return true }
        // The reader's own declaration hides the others, and Go names another package's type with its package.
        guard scope.family != .go, !units.contains(own) else { return false }
        let modules = reader(forPath: scope.path, side: scope.side)?.modules ?? []
        return modules.contains { MemberImports.module($0, importedBy: scope.path, is: path, family: scope.family) }
    }

    /// The unit a family's type names belong to: a Go file's package directory, or any other file itself.
    private static func unit(of path: String, family: MemberFamily) -> String {
        guard family == .go else { return path }
        return path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }

    private func declarations(_ side: Side) -> Declarations {
        side == .base ? base : target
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
            let isTest = isTestPath[entity.path] ?? SourcePathRole.isTest(entity.path)
            isTestPath[entity.path] = isTest
            if let type = MemberDeclarations.ownType(of: entity) {
                typeNames.insert(type, family: family)
            }
            if let result = MemberDeclarations.resultType(of: entity, language: language) {
                typeNames.insert(result: result, of: entity.name, family: family)
            }
            let typePath = typePath(of: entity)
            guard !typePath.isEmpty else { continue }
            declared.insert(type: typePath, unit: unit(of: entity.path, family: family), family: family, isTest: isTest)
            guard !MemberDeclarations.isLocal(entity, in: entities) else { continue }
            var names = Set(MemberDeclarations.declarations(in: entity, language: language, entities: entities).keys)
            if let method = MemberDeclarations.methodName(of: entity) {
                names.insert(method)
            }
            for name in names {
                declared.insert(member: name, of: typePath, family: family, isTest: isTest)
            }
        }
    }
}

/// What some of one side's files declare, by family.
private struct MemberDeclarationTables {
    /// The full paths of the types that declare each member, by member name.
    var members: [MemberFamily: [String: Set<[String]>]] = [:]
    /// The full paths of the types, by last name.
    var types: [MemberFamily: [String: Set<[String]>]] = [:]
    /// The files (Go: package directories) that declare or extend each type or are in it, by full path.
    var units: [MemberFamily: [[String]: Set<String>]] = [:]
}

/// Where a reader is, which decides what a type name in it can mean (`MemberIndex.resolve(type:in:)`) and which of
/// several files' types it can name (`MemberIndex.canSee(type:in:from:)`).
package struct MemberScope: Hashable, Sendable {
    /// The reader's file.
    package let path: String
    /// The full path of the type the reader is or is in (`MemberIndex.typePath(of:)`); empty outside any type.
    package let typePath: [String]
    package let family: MemberFamily
    /// The side the reader is read from.
    package let side: MemberIndex.Side
    /// Whether the reader is in a test path (`SourcePathRole.isTest`), so that it sees test declarations too.
    package let isTest: Bool

    package init(of entity: SourceEntity, family: MemberFamily, side: MemberIndex.Side) {
        path = entity.path
        typePath = MemberIndex.typePath(of: entity)
        self.family = family
        self.side = side
        isTest = SourcePathRole.isTest(entity.path)
    }
}
