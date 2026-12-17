/// Languages whose members can refer to each other's: TypeScript and JavaScript share one family.
package enum MemberFamily: Hashable, Sendable {
    case swift, script, python, go, rust

    package init(_ language: SourceLanguage) {
        switch language {
        case .swift: self = .swift
        case .typescript, .javascript: self = .script
        case .python: self = .python
        case .go: self = .go
        case .rust: self = .rust
        }
    }
}

/// Identifies a class declaration in a single revision, independent of its spelling elsewhere. Its file compares by
/// its path's bytes, so classes at one offset of the files at two spellings of one path are two classes.
package struct ScriptLocalClassID: Hashable, Sendable {
    package let path: String
    package let offset: Int

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.offset == rhs.offset && ExactPath.isSame(lhs.path, as: rhs.path)
    }

    package func hash(into hasher: inout Hasher) {
        hasher.combine(ExactPath(path))
        hasher.combine(offset)
    }
}

/// A callable's declared result, read in the callable's own crate and lexical scope.
package struct RustResultType: Hashable, Sendable {
    let spelling: String
    let module: RustModules.Module
    let scope: MemberScope
    let owner: RustModules.Module
    let ownerSpelling: String
    var origins: Set<RustModules.Module> = []
    var borrowedIndirections: [String] = []
    /// The generic parameters that the callable's signature can name: its own and those of its impl or trait.
    var parameters: Set<String> = []

    package var indirections: [String] {
        let written = borrowedIndirections + RustModules.receiverIndirections(spelling)
        return RustModules.receiverPointee(spelling) == "Self"
            ? written + RustModules.receiverIndirections(ownerSpelling) : written
    }
}

/// What a member read's receiver says about the type it reads.
package enum MemberReceiver: Hashable, Sendable {
    /// A known or capitalized type name
    /// or a Swift alias of one; or a constructor call or a call whose result type the analyzed files declare.
    case type(String)
    case rustResult(RustResultType)
    /// The lexical owner of Swift's `self` and `Self`, already resolved to a declaration path.
    case owner([String])
    /// A field's value type, including the declaration's unit even when the caller cannot name that type directly.
    case propertyType(MemberScope)
    case pythonImportedType(PythonReceiverImport)
    case scriptType(String, isStatic: Bool)
    case scriptImportedType(MemberScope, isStatic: Bool)
    case scriptLocalClass(ScriptLocalClassID, isStatic: Bool)
    /// A variable, which names no type unless it is a type's name with a lowercase first letter.
    case variable(String)
    /// A fresh untyped binding that can supply only a unique member-name hint.
    case weakLocal
    /// A Swift implicit member or key path such as `.python` or `\.depth`, whose type the context gives.
    case implicit
    /// A subscript result or a call whose type is unknown, an imported module or package, `super`, or a well-known
    /// global such as `console`.
    case opaque
}

/// A directory can contain both a Go package and a separate external test package. Directories compare by their
/// bytes, so a folder spelled with a precomposed accent holds another package than one spelled with it decomposed.
struct GoPackage: Hashable, Sendable {
    let directory: ExactPath
    let name: String?
}

/// The type names that the analyzed files declare on either side, by family, the Swift type aliases they declare,
/// such as `typealias Review = GraphAccessibilityReview`, and the result types their callables declare. A name that
/// aliases two types is no alias.
package struct MemberTypeNames: Equatable, Sendable {
    /// The names of the types, by family.
    package private(set) var declared: [MemberFamily: Set<String>] = [:]
    /// Each Swift alias's target's last name component, by the alias's name.
    package private(set) var aliases: [String: String] = [:]
    private(set) var swiftAliasNames: Set<String> = []
    /// The result types each callable name declares, by family.
    private var results: [MemberFamily: [String: Set<String>]] = [:]
    private(set) var rustSignatures: [String: [Int: RustModules.CallableSignature]] = [:]
    var rustResults: [String: Set<RustCallableResult>] = [:]
    /// The Rust types' full paths, each in the crates that include its file.
    var rustTypes: [RustModules.Module: Set<RustDeclaration>] = [:]
    var rustImports: [String: [RustModules.Import]] = [:]
    var rustAnonymousImports: [String: [RustModules.Import]] = [:]
    var rustGlobs: [String: [RustModules.Glob]] = [:]
    var rustLexicalBlocks: [String: [Range<Int>]] = [:]
    private var rustNominalSizing: [String: [Int: RustModules.NominalSizing]] = [:]
    /// The Rust type aliases by full path, each in the crates that include its file.
    var rustAliases: [RustModules.Module: [RustAliasEntry]] = [:]
    /// The Rust types that blocks declare, by file.
    var rustBlockTypes: [String: [RustModules.SizingDeclaration]] = [:]
    /// The associated types the Rust traits declare, by the trait's full path.
    var rustTraitAssociatedTypes: [RustModules.Module: [RustTraitAssociatedTypeEntry]] = [:]
    /// The supertraits of each Rust trait's declarations, by the trait's full path.
    var rustTraitSupertraits: [RustModules.Module: [RustTraitSupertraitsEntry]] = [:]
    /// Whether each Rust trait implies `Sized`, as far as bounds have asked, which every copy shares until the Rust
    /// facts change.
    var rustSupertraitAnswers = RustSupertraitAnswers()
    var rustAssociatedTypes: [String: [RustAssociatedTypeEntry]] = [:]
    var rustArrayLengths: [String: [RustModules.ArrayLengthConstant]] = [:]
    var rustSelfContexts: [String: [RustSelfContext]] = [:]
    let rustIndex: RustModules.Index?

    struct RustAssociatedTypeEntry: Equatable, Sendable {
        let file: String
        let declaration: RustModules.AssociatedType
    }

    struct RustAliasEntry: Equatable, Sendable {
        let file: String
        let declaration: RustModules.SizingDeclaration
    }

    struct RustTraitAssociatedTypeEntry: Equatable, Sendable {
        let file: String
        let declaration: RustModules.TraitAssociatedType
    }

    struct RustTraitSupertraitsEntry: Equatable, Sendable {
        let file: String
        let declaration: RustModules.TraitSupertraits
    }

    struct RustDeclaration: Hashable, Sendable {
        let scope: MemberScope
        let sizing: RustModules.NominalSizing?

        var file: String {
            scope.path
        }
    }

    struct RustCallableResult: Hashable, Sendable {
        let module: RustModules.Module
        let owner: RustModules.Module
        let ownerSpelling: String
        let trait: String?
        let scope: MemberScope
        let implementation: RustModules.ImplHeader?
        let methodBounds: Set<RustModules.ImplBound>
        let methodParameters: Set<String>
        let result: RustResultType?
    }

    struct RustSelfContext: Equatable, Sendable {
        let body: Range<Int>
        let spelling: String
        let scope: MemberScope
        let implementation: RustModules.ImplHeader?
        let methodBounds: Set<RustModules.ImplBound>
        let methodParameters: Set<String>
    }

    struct PythonCallable: Hashable, Sendable {
        let scope: MemberScope
        let result: String?
        let declarationOffset: Int
    }

    private(set) var pythonCallables: [String: Set<PythonCallable>] = [:]
    private var goNamesByPath: [ExactPath: String] = [:]
    private var goNamesByDirectory: [ExactPath: Set<String>] = [:]
    private var goResults: [GoPackage: [String: Set<[ReceiverTypeHint]>]] = [:]
    private var goTestResults: [GoPackage: [String: Set<[ReceiverTypeHint]>]] = [:]
    private var goEmbeddings: [GoPackage: [String: Set<String>]] = [:]
    private var goBindings: [GoPackage: [String: Set<String>]] = [:]

    init(snapshots: some Sequence<SourceSnapshot>, rustIndex: RustModules.Index? = nil) {
        self.rustIndex = rustIndex
        var ambiguous: Set<String> = []
        for snapshot in snapshots {
            switch snapshot.language {
            case .rust:
                let facts = snapshot.rustFacts
                rustSignatures[snapshot.path] = facts?.signatures
                rustImports[snapshot.path] = facts?.imports
                rustAnonymousImports[snapshot.path] = facts?.anonymousImports
                rustGlobs[snapshot.path] = facts?.globs
                rustLexicalBlocks[snapshot.path] = facts?.lexicalBlocks
                rustNominalSizing[snapshot.path] = facts?.nominalSizing
                recordRustSizingFacts(facts?.sizing, in: snapshot.path)
                rustArrayLengths[snapshot.path] = facts?.arrayLengths.filter { $0.scope != nil }
                for declaration in facts?.associatedTypes ?? [] {
                    rustAssociatedTypes[declaration.name, default: []].append(.init(
                        file: snapshot.path, declaration: declaration
                    ))
                }
            case .swift:
                for alias in snapshot.swiftAliases {
                    swiftAliasNames.insert(alias.name)
                    if let target = alias.target {
                        if aliases[alias.name, default: target] != target {
                            ambiguous.insert(alias.name)
                        }
                        aliases[alias.name] = target
                    } else {
                        ambiguous.insert(alias.name)
                    }
                }
            case .go:
                if let name = MemberImports.goPackageName(in: snapshot.text) {
                    goNamesByPath[ExactPath(snapshot.path)] = name
                    goNamesByDirectory[ExactPath(Self.goDirectory(snapshot.path)), default: []].insert(name)
                }
            default:
                break
            }
        }
        for name in ambiguous {
            aliases[name] = nil
        }
        // A bounded projection lookup must examine candidate declarations in the same order on every platform.
        for name in rustAssociatedTypes.keys {
            rustAssociatedTypes[name]?.sort {
                ($0.file, $0.declaration.offset) < ($1.file, $1.declaration.offset)
            }
        }
    }

    mutating func insert(_ type: String, family: MemberFamily) {
        declared[family, default: []].insert(type)
    }

    func rustModule(of entity: SourceEntity) -> [String]? {
        SourceLanguage(path: entity.path) == .rust ? rustIndex?.agreedPath(of: entity) : nil
    }

    func isTest(_ path: String, family: MemberFamily) -> Bool {
        (family == .rust ? rustIndex?.isTest(path) : nil) ?? SourcePathRole.isTest(path)
    }

    mutating func recordResult(
        of entity: SourceEntity, language: SourceLanguage, scope: MemberScope, enclosed: Bool
    ) {
        let result: String? = if language == .rust,
                                 let signature = rustSignatures[entity.path]?[entity.body.range.start.utf16Offset]
        {
            signature.result.flatMap { result in
                let head = RustModules.pathSegments(RustModules.receiverPointee(result)).first
                return head.map(signature.typeParameters.contains) == true ? nil : result
            }
        } else {
            MemberDeclarations.resultType(of: entity, language: language)
        }
        // A Python function nested in another body is no name a bare call elsewhere can reach.
        if let result, !(language == .python && enclosed) {
            results[scope.family, default: [:]][entity.name, default: []].insert(result)
        }
        if language == .rust, !enclosed {
            recordRust(entity, result: result, scope: scope)
        }
        if language == .python, entity.kind == .function, scope.typePath.isEmpty, !enclosed {
            let callable = PythonCallable(
                scope: scope,
                result: result,
                declarationOffset: entity.range.start.utf16Offset
            )
            pythonCallables[entity.name, default: []].insert(callable)
        }
    }

    /// Records a Rust type's path, or a Rust callable's result under its owner, once for each crate of its file.
    private mutating func recordRust(_ entity: SourceEntity, result: String?, scope: MemberScope) {
        rustSupertraitAnswers = RustSupertraitAnswers()
        let modules = rustIndex?.modules(of: entity) ?? [
            .init(crate: RustModules.crate(ofPath: entity.path), path: RustModules.module(of: entity))
        ]
        if entity.kind == .type {
            let declaration = RustDeclaration(
                scope: scope, sizing: rustNominalSizing[entity.path]?[entity.range.start.utf16Offset]
            )
            for module in modules {
                let path = module.path + [RustModules.identifier(entity.name)]
                rustTypes[.init(crate: module.crate, path: path), default: []].insert(declaration)
            }
        }
        guard MemberDeclarations.isCallable(entity.kind) else { return }
        let signature = rustSignatures[entity.path]?[entity.body.range.start.utf16Offset]
        let spelling = signature?.implementation?.owner ?? entity.resolvedContainerPath.last ?? ""
        let trait = RustModules.trait(of: entity)
        if !spelling.isEmpty {
            rustSelfContexts[entity.path, default: []].append(.init(
                body: entity.body.range.utf16Range,
                spelling: spelling,
                scope: scope,
                implementation: signature?.implementation,
                methodBounds: signature?.methodBounds ?? [],
                methodParameters: signature?.methodParameters ?? []
            ))
        }
        for module in modules {
            let owner = scope.typePath.isEmpty ? module : RustModules.Module(crate: module.crate, path: scope.typePath)
            rustResults[RustModules.identifier(entity.name), default: []].insert(.init(
                module: module,
                owner: owner,
                ownerSpelling: spelling,
                trait: trait,
                scope: scope,
                implementation: signature?.implementation,
                methodBounds: signature?.dispatchBounds ?? [],
                methodParameters: signature?.methodParameters ?? [],
                result: result.map {
                    RustResultType(
                        spelling: $0,
                        module: module,
                        scope: scope,
                        owner: owner,
                        ownerSpelling: spelling,
                        parameters: signature?.typeParameters ?? []
                    )
                }
            ))
        }
    }

    func goPackage(of path: String) -> GoPackage? {
        let directory = ExactPath(Self.goDirectory(path))
        if let name = goNamesByPath[ExactPath(path)] {
            return GoPackage(directory: directory, name: name)
        }
        let names = goNamesByDirectory[directory] ?? []
        guard names.count <= 1 else { return nil }
        return GoPackage(directory: directory, name: names.first)
    }

    mutating func insertGoResults(of entity: SourceEntity, isTest: Bool) {
        let types = ReceiverTypeHint.goResults(of: entity)
        guard !types.isEmpty, let unit = goPackage(of: entity.path) else { return }
        if isTest {
            goTestResults[unit, default: [:]][entity.name, default: []].insert(types)
        } else {
            goResults[unit, default: [:]][entity.name, default: []].insert(types)
        }
    }

    func goResult(of name: String, in path: String) -> String? {
        let types = goResults(of: name, in: path)
        return types.count == 1 ? types.first?.type : nil
    }

    func goResults(of name: String, in path: String) -> [ReceiverTypeHint] {
        guard let unit = goPackage(of: path) else { return [] }
        let production = goResults[unit]?[name] ?? []
        let visible = SourcePathRole.isTest(path) ? production.union(goTestResults[unit]?[name] ?? []) : production
        return visible.count == 1 ? visible.first ?? [] : []
    }

    mutating func insertGoEmbeddings(of entity: SourceEntity) {
        guard let unit = goPackage(of: entity.path),
              let fields = entity.body.firstDescendant(kind: "field_declaration_list")
        else { return }
        let types = fields.children.compactMap { field -> String? in
            guard field.kind == "field_declaration", field.firstChild(fieldName: "name") == nil,
                  let type = field.firstChild(fieldName: "type"),
                  let name = MemberReceiverBindings.goNamedType(of: type), !name.contains(".")
            else { return nil }
            return name
        }
        goEmbeddings[unit, default: [:]][entity.name, default: []].formUnion(types)
    }

    func goEmbeddedTypes(of name: String, in unit: GoPackage) -> Set<String> {
        goEmbeddings[unit]?[name] ?? []
    }

    mutating func insert(goBinding entity: SourceEntity) {
        guard let unit = goPackage(of: entity.path), let type = MemberReceiverBindings.goType(in: entity.body)
        else { return }
        goBindings[unit, default: [:]][entity.name, default: []].insert(type)
    }

    func goType(of name: String, in path: String) -> String? {
        guard let unit = goPackage(of: path), let types = goBindings[unit]?[name], types.count == 1 else { return nil }
        return types.first
    }

    private static func goDirectory(_ path: String) -> String {
        path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }

    /// The type that every callable of the name declares as its result, or nil when they declare none or several.
    package func result(of callable: String, family: MemberFamily) -> String? {
        guard let types = results[family]?[callable], types.count == 1 else { return nil }
        return types.first
    }
}

/// A member that a changed entity adds, changes or removes.
struct MemberDefinition {
    enum Change {
        case added, changed, removed
        /// Only the member's value or body changed, so a new read of it builds without the change.
        case body
    }

    let entity: StableID
    let member: String
    /// The last name of the type the member belongs to.
    let container: String
    /// The full path of that type (`MemberIndex.typePath(of:)`).
    let typePath: [String]
    /// The definer's file.
    let path: String
    let family: MemberFamily
    let scriptLocalClass: ScriptLocalClassID?
    /// Whether the member is the method entity itself, rather than a declaration in a type's or method's body.
    let isMethod: Bool
    /// A Swift enum case or type property can be named by an implicit member expression such as `.empty`.
    /// A static script method can also be named through its class.
    let isTypeLevel: Bool
    /// A script class may declare an instance and a static field with the same name.
    let scriptAccessLevels: Set<Bool>
    let change: Change
    /// Whether both the base and the target declare the definer.
    let isModified: Bool
    /// Whether the definer is in a test path (`SourcePathRole.isTest`), which only test readers link to.
    let isTest: Bool
}

/// A member that a changed entity starts or stops reading.
struct MemberUse {
    let entity: StableID
    let member: String
    /// The receivers that one side reads the member through more often than the other side does: the target, for a
    /// read that starts. Never empty.
    let receivers: Set<MemberReceiver>
    /// The identifiers in the reader's tokens and declaration header, which name the type an implicit member reads.
    let names: Set<String>
    /// Whether the reader stops reading the member, rather than starts.
    let isGone: Bool
    /// Whether the reader reads the member through a Swift key path such as `\.depth`, which can name an instance
    /// member, unlike an implicit member expression such as `.empty`.
    let readsKeyPath: Bool
    /// Where the reader is on the side that reads the member more often: the base, for a read that stops.
    let scope: MemberScope

    var family: MemberFamily {
        scope.family
    }

    /// Whether the reader is in a test path (`SourcePathRole.isTest`), so that it sees test definers too.
    var isTest: Bool {
        scope.isTest
    }
}

/// A revision's changed entities' member definitions and uses, and the member index of its analyzed files.
struct MemberRevision {
    /// Definitions by member name, in path and source order.
    private(set) var definitions: [String: [MemberDefinition]] = [:]
    /// Uses in path and source order, then member order.
    private(set) var uses: [MemberUse] = []
    let index: MemberIndex

    init(files: [FileFlowDelta]) {
        index = MemberIndex(files: files)
        // Each side of a change reads with its own path's entities and snapshot, which differ from the file's when
        // the entity moved between files.
        for file in files {
            for change in file.entityChanges where change.kind != .unchanged {
                guard let id = change.entityID else { continue }
                let olds = change.old.map { index.entities(atPath: $0.path, side: .base) } ?? []
                let news = change.new.map { index.entities(atPath: $0.path, side: .target) } ?? []
                for definition in Self.definitions(of: change, id: id, base: olds, target: news, index: index) {
                    definitions[definition.member, default: []].append(definition)
                }
                uses += Self.uses(of: change, id: id, index: index)
            }
        }
    }

    // MARK: Definitions

    /// The members a change adds, changes or removes, in name order.
    private static func definitions(
        of change: EntityChange,
        id: StableID,
        base olds: [SourceEntity],
        target news: [SourceEntity],
        index: MemberIndex
    ) -> [MemberDefinition] {
        let old = change.old.flatMap {
            index.scriptLocalClass(of: $0, side: .base) == nil && MemberDeclarations.isLocal($0, in: olds) ? nil : $0
        }
        let new = change.new.flatMap {
            index.scriptLocalClass(of: $0, side: .target) == nil && MemberDeclarations.isLocal($0, in: news) ? nil : $0
        }
        let oldLanguage = old.flatMap { SourceLanguage(path: $0.path) }
        let newLanguage = new.flatMap { SourceLanguage(path: $0.path) }
        let before = old.flatMap { entity in
            oldLanguage.map {
                MemberDeclarations.declarations(
                    in: entity,
                    language: $0,
                    entities: olds,
                    pythonCaptured: index.pythonCapturedBindings(of: entity, side: .base)
                )
            }
        } ?? [:]
        let after = new.flatMap { entity in
            newLanguage.map {
                MemberDeclarations.declarations(
                    in: entity,
                    language: $0,
                    entities: news,
                    pythonCaptured: index.pythonCapturedBindings(of: entity, side: .target)
                )
            }
        } ?? [:]
        var changes = MemberDeclarations.changes(from: before, to: after)
        var methods: Set<String> = []
        let oldMethod = old.flatMap(MemberDeclarations.methodName(of:))
        let newMethod = new.flatMap(MemberDeclarations.methodName(of:))
        if let newMethod, newMethod != oldMethod {
            changes[newMethod] = .added
            methods.insert(newMethod)
        }
        if let oldMethod, oldMethod != newMethod {
            changes[oldMethod] = .removed
            methods.insert(oldMethod)
        }
        if let old, let new, let newMethod, newMethod == oldMethod {
            changes[newMethod] = MemberDeclarations.hasSameSignature(old, as: new) ? .body : .changed
            methods.insert(newMethod)
        }
        return changes.keys.sorted().compactMap { name in
            guard let kind = changes[name],
                  let entity = kind == .removed ? old : new,
                  let language = kind == .removed ? oldLanguage : newLanguage,
                  let container = MemberDeclarations.container(of: entity, language: language)
            else { return nil }
            let declaration = kind == .removed ? before[name] : after[name]
            let isMethod = methods.contains(name)
            let family = MemberFamily(language)
            let accessLevels: Set<Bool> = if family != .script {
                []
            } else if isMethod {
                [MemberDeclarations.isStatic(entity)]
            } else {
                Set(declaration?.receiverTypes.map(\.isStatic) ?? [false])
            }
            return MemberDefinition(
                entity: id,
                member: name,
                container: container,
                typePath: index.indexedTypePath(of: entity, side: kind == .removed ? .base : .target),
                path: entity.path,
                family: family,
                scriptLocalClass: index.scriptLocalClass(of: entity, side: kind == .removed ? .base : .target),
                isMethod: isMethod,
                isTypeLevel: declaration?.isTypeLevel == true || isMethod && accessLevels.contains(true),
                scriptAccessLevels: accessLevels,
                change: kind,
                isModified: change.old != nil && change.new != nil,
                isTest: index.typeNames(on: kind == .removed ? .base : .target).isTest(entity.path, family: family)
            )
        }
    }

    // MARK: Uses

    /// The members the change starts reading, then those it stops reading, each in name order.
    private static func uses(of change: EntityChange, id: StableID, index: MemberIndex) -> [MemberUse] {
        guard let entity = change.new ?? change.old, let language = SourceLanguage(path: entity.path) else {
            return []
        }
        let family = MemberFamily(language)
        func sideReads(of sideEntity: SourceEntity?, on side: MemberIndex.Side) -> MemberReads? {
            sideEntity.flatMap { index.reads(of: $0, side: side) }
        }
        let before = sideReads(of: change.old, on: .base)
        let after = sideReads(of: change.new, on: .target)
        func changed(_ reads: MemberReads?, over other: MemberReads?, isGone: Bool) -> [MemberUse] {
            guard let reads, let reader = isGone ? change.old : change.new else { return [] }
            let scope = index.scope(of: reader, family: family, side: isGone ? .base : .target)
            return reads.receivers.keys.sorted().compactMap { member in
                // Only the receivers that the side reads more often say which type the new reads are about, even
                // when the other side reads the member as often through other receivers.
                let receivers = reads.receivers[member] ?? []
                let current = Dictionary(grouping: receivers) {
                    index.identityAcrossRevisions(of: $0, side: scope.side)
                }
                let previous = Dictionary(grouping: other?.receivers[member] ?? []) {
                    index.identityAcrossRevisions(of: $0, side: isGone ? .target : .base)
                }
                let added = Set(current.flatMap { identity, matches in
                    matches.dropFirst(previous[identity]?.count ?? 0)
                })
                guard !added.isEmpty else { return nil }
                return MemberUse(
                    entity: id,
                    member: member,
                    receivers: added,
                    names: reads.names,
                    isGone: isGone,
                    readsKeyPath: reads.keyPathMembers.contains(member),
                    scope: scope
                )
            }
        }
        return changed(after, over: before, isGone: false) + changed(before, over: after, isGone: true)
    }
}
