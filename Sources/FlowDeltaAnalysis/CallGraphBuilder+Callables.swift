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
    /// The crate and module of a Rust callable.
    var rustModule: RustModuleKey?
}

/// A Rust module: its crate (`RustModules.crate(ofPath:)`) and its path from the crate's root.
struct RustModuleKey: Hashable, Sendable {
    let crate: String
    let path: [String]

    init(crate: String, path: [String]) {
        self.crate = crate
        self.path = path
    }

    init(of entity: SourceEntity) {
        self.init(crate: RustModules.crate(ofPath: entity.path), path: RustModules.module(of: entity))
    }

    /// The module of a Rust entity; nil for an entity of another language.
    init?(ofRust entity: SourceEntity) {
        guard SourceLanguage(path: entity.path) == .rust else { return nil }
        self.init(of: entity)
    }
}

/// One side's callables, by family and name, the functions declared inside other callables, and the side's imports.
struct SideCallables {
    /// The callables that are not declared inside another callable, by family and name.
    private(set) var byName: [MemberFamily: [String: [Callable]]] = [:]
    /// The functions declared directly inside each callable, by the enclosing entity's ID and then by name.
    private(set) var locals: [StableID: [String: [Callable]]] = [:]
    private(set) var scriptFunctionsByOffset: [String: [Int: Callable]] = [:]
    private(set) var scriptLocalMethods: [ScriptLocalClassID: [String: [Callable]]] = [:]
    /// The callable that each callable is declared directly inside, by entity ID.
    private(set) var encloser: [StableID: StableID] = [:]
    /// What each Python, Go, TypeScript and JavaScript file's imports say, by path.
    let imports: [String: CallImports]
    let scriptModulesByStem: [String: [String: ScriptModuleFacts]]
    let goPackagePaths: [String: String]
    /// The Rust crates of the side's files, by the name other crates use for them (`RustModules.crateName(ofCrate:)`).
    let rustCrates: [String: Set<String>]
    let modulePythonImports: [String: PythonModuleImports]
    private(set) var pythonImports: [StableID: [ScopedPythonImport]] = [:]
    private(set) var pythonClassScopes: [StableID: [PythonClassScope]] = [:]

    /// The crates of the Rust snapshots, by the name other crates use for them.
    private static func rustCrates(of snapshots: [SourceSnapshot]) -> [String: Set<String>] {
        snapshots.reduce(into: [:]) { result, snapshot in
            guard snapshot.language == .rust else { return }
            let crate = RustModules.crate(ofPath: snapshot.path)
            if let name = RustModules.crateName(ofCrate: crate) {
                result[name, default: []].insert(crate)
            }
        }
    }

    init(
        _ entries: [(entity: SourceEntity, node: StableID)],
        snapshots: [SourceSnapshot],
        modulePythonImports: [String: PythonModuleImports],
        index: MemberIndex,
        side: MemberIndex.Side
    ) {
        self.modulePythonImports = modulePythonImports
        imports = snapshots.reduce(into: [:]) { result, snapshot in
            guard !snapshot.path.isEmpty, snapshot.language != .swift else { return }
            if let facts = index.reader(forPath: snapshot.path, side: side)?.scriptFacts {
                result[snapshot.path] = CallImports(scriptFacts: facts)
            } else {
                result[snapshot.path] = snapshot.language == .python
                    ? modulePythonImports[snapshot.path]?.imports
                    : CallImports(text: snapshot.text, language: snapshot.language)
            }
        }
        scriptModulesByStem = snapshots.reduce(into: [:]) { result, snapshot in
            guard let facts = index.reader(forPath: snapshot.path, side: side)?.scriptFacts else { return }
            let stem = MemberImports.scriptStem(of: snapshot.path)
            result[stem, default: [:]][snapshot.path] = facts
        }
        goPackagePaths = snapshots.reduce(into: [:]) { $0[$1.path] = $1.goPackageImportPath }
        rustCrates = Self.rustCrates(of: snapshots)
        for (_, group) in Dictionary(grouping: entries, by: \.entity.path) {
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
            let callable = Callable(
                node: node,
                path: entity.path,
                declarationOffset: entity.range.start.utf16Offset,
                containerPath: index.indexedTypePath(of: entity, side: side),
                isFree: entity.kind == .function && entity.resolvedContainerPath.isEmpty,
                isStatic: MemberReader.isStatic(entity),
                isTest: SourcePathRole.isTest(entity.path),
                isSwiftProtocolRequirement: requirement,
                swiftRequirementSignature: swiftSignature,
                parameters: CallParameters(of: entity, language: language),
                rustModule: RustModuleKey(ofRust: entity)
            )
            if MemberFamily(language) == .script, entity.kind == .function {
                scriptFunctionsByOffset[entity.path, default: [:]][callable.declarationOffset] = callable
            }
            add(
                callable,
                named: MemberReferences.identifier(entity.name),
                family: MemberFamily(language),
                entity: entity,
                localClass: index.scriptLocalClass(of: entity, side: side)
            )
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
        let matching = stems.filter { group in group.contains { scriptModulesByStem[$0]?.isEmpty == false } }
        return matching.count == 1 ? matching[0] : []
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
        if let facts = scriptModulesByStem[stem]?[stem + exact] {
            return [(stem + exact, facts)]
        }
        let found = sources.compactMap { suffix in
            scriptModulesByStem[stem]?[stem + suffix].map { (key: stem + suffix, value: $0) }
        }
        return found.isEmpty ? nil : found.count == 1 ? found : []
    }
}
