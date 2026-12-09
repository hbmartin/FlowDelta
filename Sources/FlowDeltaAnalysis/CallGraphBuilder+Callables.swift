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
    /// What the callable's declaration says about the arguments it takes, in Swift and Go.
    let parameters: CallParameters?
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
    let modulePythonImports: [String: PythonModuleImports]
    private(set) var pythonImports: [StableID: [ScopedPythonImport]] = [:]
    private(set) var pythonClassScopes: [StableID: [PythonClassScope]] = [:]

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
        let types = index.typeNames(on: side)
        let builtinVoid = types.aliases["Void"] == nil && types.declared[.swift]?.contains("Void") != true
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
                ? SwiftRequirementSignature(entity, builtinVoid: builtinVoid) : nil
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
                parameters: CallParameters(of: entity, language: language)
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
