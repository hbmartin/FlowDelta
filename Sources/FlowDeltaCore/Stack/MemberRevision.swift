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

/// Identifies a class declaration in a single revision, independent of its spelling elsewhere.
package struct ScriptLocalClassID: Hashable, Sendable {
    package let path: String
    package let offset: Int
}

/// A callable's declared result, read in the callable's own crate and lexical scope.
package struct RustResultType: Hashable, Sendable {
    let spelling: String
    let module: RustModules.Module
    let scope: MemberScope
    let owner: RustModules.Module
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

/// A directory can contain both a Go package and a separate external test package.
struct GoPackage: Hashable, Sendable {
    let directory: String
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
    private var rustSignatures: [String: [Int: RustModules.CallableSignature]] = [:]
    private var rustResults: [String: Set<RustCallableResult>] = [:]
    /// The Rust types' full paths, each in the crates that include its file.
    private var rustTypes: Set<RustModules.Module> = []
    private var rustImports: [String: [RustModules.Import]] = [:]
    private let rustIndex: RustModules.Index?

    private struct RustCallableResult: Hashable, Sendable {
        let owner: RustModules.Module
        let result: RustResultType?
    }

    struct PythonCallable: Hashable, Sendable {
        let scope: MemberScope
        let result: String?
        let declarationOffset: Int
    }

    private(set) var pythonCallables: [String: Set<PythonCallable>] = [:]
    private var goNamesByPath: [String: String] = [:]
    private var goNamesByDirectory: [String: Set<String>] = [:]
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
                rustSignatures[snapshot.path] = snapshot.rustFacts?.signatures
                rustImports[snapshot.path] = snapshot.rustFacts?.imports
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
                    goNamesByPath[snapshot.path] = name
                    goNamesByDirectory[Self.goDirectory(snapshot.path), default: []].insert(name)
                }
            default:
                break
            }
        }
        for name in ambiguous {
            aliases[name] = nil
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
            signature.result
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
        let modules = rustIndex?.modules(of: entity) ?? [
            .init(crate: RustModules.crate(ofPath: entity.path), path: RustModules.module(of: entity))
        ]
        if entity.kind == .type {
            rustTypes.formUnion(modules.map { .init(crate: $0.crate, path: scope.typePath) })
        }
        guard MemberDeclarations.isCallable(entity.kind) else { return }
        for module in modules {
            let owner = scope.typePath.isEmpty ? module : RustModules.Module(crate: module.crate, path: scope.typePath)
            rustResults[RustModules.identifier(entity.name), default: []].insert(.init(
                owner: owner,
                result: result.map { RustResultType(spelling: $0, module: module, scope: scope, owner: owner) }
            ))
        }
    }

    func goPackage(of path: String) -> GoPackage? {
        let directory = Self.goDirectory(path)
        if let name = goNamesByPath[path] {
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

    /// The result of the callable that a call names through an owner's path, within the crate that the path names;
    /// nil when no callable of the name answers, and `.some(nil)` when those that do disagree. The owners at the path
    /// itself answer first, then those a re-export can bring there (`rustOwnerTier`).
    func rustResult(of callable: String, through owner: String, in module: [String], file: String, at offset: Int)
        -> RustResultType??
    {
        guard let rustIndex else { return nil }
        let written = RustModules.pathSegments(owner)
        let absolute = owner.hasPrefix("::")
        let inline = Array(module.dropFirst(RustModules.module(ofPath: file).count))
        let imports = rustImports[file, default: []].filter {
            $0.module == inline && ($0.scope?.contains(offset) ?? true)
        }
        let named = rustResults[RustModules.identifier(callable), default: []]
        var tiers: [Set<RustCallableResult>] = [[], [], []]
        for location in rustIndex.modules(at: file) {
            let local = RustModules.Module(crate: location.crate, path: location.path + inline)
            // The path that the visible imports make of the written one, as `qualifierModules` expands it.
            let expansion = RustModules.expandImports(
                written,
                imports: imports,
                absolute: absolute,
                qualifier: true,
                localModule: { rustIndex.declaresModule(.init(crate: local.crate, path: local.path + [$0])) },
                importsModule: { rustIndex.importsModule($0, from: local) }
            )
            let expanded = expansion?.path ?? written
            let relative = Array(expanded.drop { ["crate", "self", "super"].contains($0) })
            let placed = rustIndex.placesHead(of: expanded, absolute: expansion?.absolute ?? absolute, from: local)
            for qualified in rustIndex.qualifierModules(written, from: local, imports: imports, absolute: absolute) {
                let suffix = qualified.crate == location.crate && !absolute ? relative : qualified.path
                let nominal = Array(qualified.path.dropLast()) + qualified.path.suffix(1).map(RustModules.typeStem)
                // Only a path into the analyzed files that declares no type itself can be a re-export of one.
                let reexports = placed && !rustTypes.contains(.init(crate: qualified.crate, path: nominal))
                for result in named where qualified.crate == result.owner.crate {
                    let tier = Self.rustOwnerTier(
                        result.owner.path, path: qualified.path, suffix: suffix, reexports: reexports
                    )
                    if let tier {
                        tiers[tier].insert(result)
                    }
                }
            }
        }
        guard let results = tiers.first(where: { !$0.isEmpty }) else { return nil }
        return .some(agreedRustResult(of: results))
    }

    /// How well a callable's owner answers a call through a path that resolves to `path`, lower first: 0 for that
    /// path itself; 1 for an owner that ends with `suffix`, the path as its imports expand it, or with its type
    /// stems, which a re-export of the owner or of a module around it brings there; 2 for an owner whose name alone
    /// is the path's type, when the path `reexports`: it starts in the analyzed files and declares no type itself, so
    /// its module can only re-export the type. Nil for any other owner.
    private static func rustOwnerTier(_ owner: [String], path: [String], suffix: [String], reexports: Bool) -> Int? {
        if owner == path {
            return 0
        }
        let nominal = suffix.map(RustModules.typeStem)
        guard let type = nominal.last else { return nil }
        if owner.suffix(suffix.count).elementsEqual(suffix) || owner.suffix(nominal.count).elementsEqual(nominal) {
            return 1
        }
        return reexports && type.first?.isUppercase == true && owner.last == type ? 2 : nil
    }

    /// What decides the type that a declared result names: the owner alone for `Self`, and otherwise the spelling
    /// and where it is read, which are the file, its inline module and the block-scoped `use` declarations around
    /// the callable.
    private struct RustResultMeaning: Hashable {
        let spelling: String
        let owner: [String]
        var file: String?
        var inlineModule: [String] = []
        var blockImports: Set<RustModules.Import> = []
    }

    /// The result that every one of the callables declares, or nil when one declares none or two name different
    /// types. Several `impl From<_> for Cart` each declare `from`, and a file that two crates include declares each
    /// of its callables once per crate; the one read through the smallest crate, then the first in its file, stands
    /// for those that agree.
    private func agreedRustResult(of callables: Set<RustCallableResult>) -> RustResultType? {
        let declared = callables.compactMap(\.result)
        guard declared.count == callables.count, Set(declared.map(rustMeaning)).count == 1 else { return nil }
        return declared.min { first, second in
            (first.module.crate, first.scope.path, first.scope.rustOffset ?? -1)
                < (second.module.crate, second.scope.path, second.scope.rustOffset ?? -1)
        }
    }

    private func rustMeaning(of result: RustResultType) -> RustResultMeaning {
        guard result.spelling != "Self" else { return RustResultMeaning(spelling: "Self", owner: result.owner.path) }
        let scope = result.scope
        let offset = scope.rustOffset ?? -1
        return RustResultMeaning(
            spelling: result.spelling,
            owner: result.owner.path,
            file: scope.path,
            inlineModule: scope.rustInlineModule,
            blockImports: Set(rustImports[scope.path, default: []].filter { binding in
                binding.module == scope.rustInlineModule && binding.scope?.contains(offset) == true
            })
        )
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
