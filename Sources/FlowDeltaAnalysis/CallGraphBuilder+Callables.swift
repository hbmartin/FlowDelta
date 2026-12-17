import FlowDeltaCore

/// A callable that calls can resolve to, on one side.
struct Callable {
    let node: StableID
    let path: String
    let declarationOffset: Int
    /// The full path of the type the callable is declared in (`MemberIndex.typePath(of:)`); empty outside types.
    let containerPath: [String]
    /// Whether the callable is a function declared outside any type.
    let isFree: Bool
    let isStatic: Bool
    let isTest: Bool
    let isSwiftProtocolRequirement: Bool
    let swiftRequirementSignature: SwiftRequirementSignature?
    /// What the callable's declaration says about the arguments it takes, in Swift, Go and Rust.
    let parameters: CallParameters?
    var rustModules: Set<RustModules.Module> = []
    var rustTrait: String?
    var rustTraitOrigins: [RustModules.Module: Set<MemberTypeNames.RustTraitOrigin>] = [:]
    var rustTraitScope: MemberScope?
    var rustImplOwner: String?
    /// The type parameters of the impl that declares the callable, which `rustImplOwner` can name; nil where the
    /// callable's signature is unknown.
    var rustImplParameters: Set<String>?
    var rustReceiverIndirections: [String]?
    var rustPinnedIndirections: [String]?

    fileprivate mutating func recordRustReceiver(
        for entity: SourceEntity,
        signature: RustModules.CallableSignature?,
        index: MemberIndex,
        side: MemberIndex.Side
    ) {
        guard let owner = rustImplOwner else { return }
        let names = index.typeNames(on: side)
        let scope = MemberScope(of: entity, family: .rust, side: side)
        if let signature {
            rustImplParameters = signature.implementationParameters ?? []
            rustReceiverIndirections = names.rustEffectiveReceiver(
                signature, owner: owner, modules: rustModules, scope: scope
            )
            if let explicit = signature.explicitReceiver, !rustModules.isEmpty {
                let pointees = rustModules.compactMap { names.rustPinnedPointee(explicit, in: $0, scope: scope) }
                if pointees.count == rustModules.count, Set(pointees).count == 1, let pointee = pointees.first,
                   RustModules.receiverPointee(pointee) == "Self"
                {
                    rustPinnedIndirections = RustModules.receiverIndirections(pointee)
                }
            }
        }
        if let trait = rustTrait {
            let declaration = signature?.implementationOffset.map(scope.atRustOffset) ?? scope
            rustTraitScope = declaration
            rustTraitOrigins = Dictionary(uniqueKeysWithValues: rustModules.map {
                ($0, names.rustTraitOrigins(trait, in: $0, scope: declaration))
            })
        }
    }
}

/// One side's callables, by family and name, the functions declared inside other callables, and the side's imports.
/// Its maps by file key each file by the bytes of its path, as git tells files apart, so two files whose paths differ
/// only in how an accent is composed keep their own imports, package and functions.
struct SideCallables {
    /// The callables that are not declared inside another callable, by family and name.
    private(set) var byName: [MemberFamily: [String: [Callable]]] = [:]
    /// The functions declared directly inside each callable, by the enclosing entity's ID and then by name.
    private(set) var locals: [StableID: [String: [Callable]]] = [:]
    private(set) var scriptFunctionsByOffset: [ExactPath: [Int: Callable]] = [:]
    private(set) var scriptLocalMethods: [ScriptLocalClassID: [String: [Callable]]] = [:]
    /// The callable that each callable is declared directly inside, by entity ID.
    private(set) var encloser: [StableID: StableID] = [:]
    /// What each Python, Go, TypeScript and JavaScript file's imports say, by path.
    let imports: [ExactPath: CallImports]
    /// Each TypeScript and JavaScript file's module facts, by its path's stem and then its path.
    let scriptModulesByStem: [ExactPath: [ExactPath: ScriptModuleFacts]]
    let goPackagePaths: [ExactPath: String]
    let rustModules: RustModules.Index
    let modulePythonImports: [ExactPath: PythonModuleImports]
    private(set) var pythonImports: [StableID: [ScopedPythonImport]] = [:]
    private(set) var pythonClassScopes: [StableID: [PythonClassScope]] = [:]

    init(
        _ entries: [(entity: SourceEntity, node: StableID)],
        snapshots: [SourceSnapshot],
        modulePythonImports: [ExactPath: PythonModuleImports],
        index: MemberIndex,
        side: MemberIndex.Side
    ) {
        self.modulePythonImports = modulePythonImports
        imports = Self.snapshotImports(snapshots, index: index, side: side, python: modulePythonImports)
        scriptModulesByStem = snapshots.reduce(into: [:]) { result, snapshot in
            guard let facts = index.reader(forPath: snapshot.path, side: side)?.scriptFacts else { return }
            let stem = MemberImports.scriptStem(of: snapshot.path)
            result[ExactPath(stem), default: [:]][ExactPath(snapshot.path)] = facts
        }
        goPackagePaths = snapshots.reduce(into: [:]) { $0[ExactPath($1.path)] = $1.goPackageImportPath }
        rustModules = index.rustModules[side] ?? RustModules.Index(snapshots: snapshots)
        let rustSignatures = Dictionary(snapshots.compactMap { snapshot in
            snapshot.rustFacts.map { (ExactPath(snapshot.path), $0.signatures) }
        }) { first, _ in first }
        for (_, group) in Dictionary(grouping: entries, by: { ExactPath($0.entity.path) }) {
            // Outer callables first, so the open ones on the stack are the ones that contain the next.
            let sorted = group.map(\.entity).sorted {
                ($0.range.start, $1.range.end, $0.id) < ($1.range.start, $0.range.end, $1.id)
            }
            var open: [SourceEntity] = []
            for entity in sorted {
                while let last = open.last,
                      !(last.range.start <= entity.range.start && entity.range.end <= last.range.end)
                {
                    open.removeLast()
                }
                if let last = open.last, last.range != entity.range {
                    encloser[entity.id] = last.id
                }
                open.append(entity)
            }
        }
        for (entity, node) in entries {
            guard let language = SourceLanguage(path: entity.path) else { continue }
            if language == .python {
                pythonImports[entity.id] = ScopedPythonImport.inBody(entity.body)
                if entity.body.text.contains("class") {
                    pythonClassScopes[entity.id] = PythonClassScope.inBody(entity.body)
                }
            }
            let requirement = language == .swift && index.isSwiftProtocolRequirement(entity, side: side)
            let swiftSignature = language == .swift
                && (requirement || index.isSwiftExtensionMember(entity, side: side))
                ? SwiftRequirementSignature(
                    entity,
                    builtinVoid: index.hasUnshadowedSwiftVoid(for: entity, side: side)
                ) :
                nil
            let signature = rustSignatures[ExactPath(entity.path)]?[entity.body.range.start.utf16Offset]
            var callable = Callable(
                node: node,
                path: entity.path,
                declarationOffset: entity.range.start.utf16Offset,
                containerPath: index.indexedTypePath(of: entity, side: side),
                isFree: entity.kind == .function && entity.resolvedContainerPath.isEmpty,
                isStatic: MemberReader.isStatic(entity),
                isTest: language == .rust ? rustModules.isTest(entity.path) : SourcePathRole.isTest(entity.path),
                isSwiftProtocolRequirement: requirement,
                swiftRequirementSignature: swiftSignature,
                parameters: CallParameters(
                    of: entity,
                    language: language,
                    rustSignature: signature
                ),
                rustModules: language == .rust ? rustModules.modules(of: entity) : [],
                rustTrait: language == .rust ? RustModules.trait(of: entity) : nil,
                rustImplOwner: language == .rust ? entity.resolvedContainerPath.last : nil
            )
            callable.recordRustReceiver(for: entity, signature: signature, index: index, side: side)
            if MemberFamily(language) == .script, entity.kind == .function {
                scriptFunctionsByOffset[ExactPath(entity.path), default: [:]][callable.declarationOffset] = callable
            }
            let entityName = language == .rust ? RustModules.identifier(entity.name) : MemberReferences
                .identifier(entity.name)
            add(
                callable,
                named: entityName,
                family: MemberFamily(language),
                entity: entity,
                localClass: index.scriptLocalClass(of: entity, side: side)
            )
        }
    }

    private static func snapshotImports(
        _ snapshots: [SourceSnapshot],
        index: MemberIndex,
        side: MemberIndex.Side,
        python: [ExactPath: PythonModuleImports]
    ) -> [ExactPath: CallImports] {
        snapshots.reduce(into: [:]) { result, snapshot in
            guard !snapshot.path.isEmpty, snapshot.language != .swift else { return }
            let key = ExactPath(snapshot.path)
            if let facts = index.reader(forPath: snapshot.path, side: side)?.scriptFacts {
                result[key] = CallImports(scriptFacts: facts)
            } else if snapshot.language == .rust {
                result[key] = CallImports(rustFacts: snapshot.rustFacts)
            } else {
                result[key] = snapshot.language == .python
                    ? python[key]?.imports
                    : CallImports(text: snapshot.text, language: snapshot.language)
            }
        }
    }

    private mutating func add(
        _ callable: Callable,
        named name: String,
        family: MemberFamily,
        entity: SourceEntity,
        localClass: ScriptLocalClassID?
    ) {
        if let localClass {
            scriptLocalMethods[localClass, default: [:]][name, default: []].append(callable)
        } else if let parent = encloser[entity.id] {
            locals[parent, default: [:]][name, default: []].append(callable)
        } else {
            byName[family, default: [:]][name, default: []].append(callable)
        }
    }
}

extension SideCallables {
    typealias ScriptModule = (key: String, value: ScriptModuleFacts)

    /// An unconfigured root alias is unambiguous only if one candidate root has a module.
    func unambiguousScriptStems(_ module: String, importedBy importer: String) -> [String]? {
        guard let paths = MemberImports.scriptModulePaths(for: module, importedBy: importer) else { return nil }
        let stems = paths.map { $0.isEmpty ? ["index"] : [$0, $0 + "/index"] }
        guard module.hasPrefix("@/") || module.hasPrefix("~/") else { return stems.flatMap(\.self) }
        let matching = stems.filter { group in
            group.contains { scriptModulesByStem[ExactPath($0)]?.isEmpty == false }
        }
        return matching.count == 1 ? matching[0] : []
    }

    /// The files whose path, without its extension, is the stem byte for byte, with their module facts.
    func scriptModules(stem: String) -> [ScriptModule] {
        (scriptModulesByStem[ExactPath(stem)] ?? [:]).map { (key: $0.key.path, value: $0.value) }
    }

    /// Whether the file at the path is one of the module's, whose stems are `stems`: whether its path without its
    /// extension is one of them byte for byte, as git tells files apart.
    static func isScriptModule(_ path: String, among stems: [String]) -> Bool {
        let stem = MemberImports.scriptStem(of: path)
        return stems.contains { ExactPath.isSame($0, as: stem) }
    }

    /// The file that `require(module)` loads, as Node finds it, or the TypeScript source compiled to that file: an
    /// explicit extension's own file, or else its unique TypeScript counterpart (`.js` to `.ts` or `.tsx`, `.jsx` to
    /// `.tsx`, `.mjs` to `.mts`, `.cjs` to `.cts`); without one, the module's file before its `index`, each as `.js`
    /// or else as its unique `.ts`, `.tsx` or `.jsx` source. Empty when no file, several sources, or several of an
    /// alias's candidate paths match.
    func requireModules(_ module: String, importedBy importer: String) -> [ScriptModule] {
        guard !MemberImports.isScriptDeclarationFile(module),
              let paths = MemberImports.scriptModulePaths(for: module, importedBy: importer)
        else { return [] }
        let extensionless = MemberImports.scriptStem(of: module)
        let resolved: [[ScriptModule]]
        if extensionless != module {
            let suffix = String(module.dropFirst(extensionless.count))
            let sources: [String] = switch suffix {
            case ".js": [".ts", ".tsx"]
            case ".jsx": [".tsx"]
            case ".mjs": [".mts"]
            case ".cjs": [".cts"]
            default: []
            }
            resolved = paths.filter { !$0.isEmpty }.compactMap { scriptModule($0, exact: suffix, sources: sources) }
        } else {
            resolved = paths.compactMap { path in
                let stems = path.isEmpty ? ["index"] : [path, path + "/index"]
                return stems.lazy.compactMap {
                    scriptModule($0, exact: ".js", sources: [".ts", ".tsx", ".jsx"])
                }.first
            }
        }
        return resolved.count == 1 ? resolved[0] : []
    }

    /// The file of the stem with the exact extension, or else its only file with one of the source extensions; nil
    /// when it has neither, and empty when it has several sources.
    private func scriptModule(_ stem: String, exact: String, sources: [String]) -> [ScriptModule]? {
        let files = scriptModulesByStem[ExactPath(stem)]
        if let facts = files?[ExactPath(stem + exact)] {
            return [(stem + exact, facts)]
        }
        let found = sources.compactMap { suffix in
            files?[ExactPath(stem + suffix)].map { (key: stem + suffix, value: $0) }
        }
        return found.isEmpty ? nil : found.count == 1 ? found : []
    }
}
