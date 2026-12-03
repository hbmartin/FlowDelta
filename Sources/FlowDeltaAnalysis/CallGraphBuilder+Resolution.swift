import FlowDeltaCore

/// Resolves the calls in a revision's callables to the callables of its analyzed files, unchanged ones included.
///
/// A call resolves only to a callable of the caller's side (the base for a base body, the target otherwise) and
/// language family (TypeScript and JavaScript are one), and a caller outside test paths never resolves to a callable
/// in one (`SourcePathRole.isTest`): those are dropped before any check that a match is unique. A function declared
/// inside another callable is visible only to bare calls from the callable it is declared in and the callables
/// inside that one.
///
/// A **member call** `x.N()` resolves by what `MemberReader` says its receiver is:
/// - a type `T` (`self`, a type name or alias, a constructor call, or a call that declares its result): `T`'s
///   callable `N`, as `.receiver`.
/// - a variable `v`: the callable `N` of the type named after `v`, such as `Cart` for `cart`, as `.receiver`; when
///   no type is named after `v`, the callable `N` of the only type that declares a member `N` on either side,
///   unless `N` is a common name, as `.name`.
/// - a Go package or Python module the file imports: the free function `N` in a directory (Go) or file (Python)
///   of that name, as `.direct`.
/// - a Swift implicit member, `super`, a subscript, an unknown call result or anything else: the external node.
///
/// A **bare call** `N()` resolves to a function declared inside the caller, or around it, as `.direct`. Otherwise a
/// name the caller binds (a parameter, a name in its declaration header, or a Swift local binding) calls the external
/// node. Otherwise, in Swift, the callable `N` of the caller's innermost type that has one, as `.receiver`, and then
/// a free function `N`, as `.direct`; in Python, TypeScript and JavaScript a free function `N` in the same file or,
/// when the file imports `N`, in any file; in Go a free function `N` in the same directory.
///
/// When several callables still match, a Swift call keeps those whose parameter labels its arguments match. A call
/// that still matches more than one callable, or none, calls the external node of its name.
struct CallResolver {
    typealias Callee = CallGraphBuilder.Callee
    private typealias Resolved = (node: StableID, resolution: CallResolution)

    private let index: MemberIndex
    private let base: SideCallables
    private let target: SideCallables
    /// The types whose every declaration, and every declaration in them, is in a test path, by family.
    private let testOnlyTypes: [MemberFamily: Set<String>]

    init(files: [FileFlowDelta]) {
        index = MemberIndex(files: files)
        var olds: [(entity: SourceEntity, node: StableID)] = []
        var news: [(entity: SourceEntity, node: StableID)] = []
        var containers = ContainerRoles()
        for file in files {
            for change in file.entityChanges {
                change.old.map { containers.insert($0) }
                change.new.map { containers.insert($0) }
                guard CallGraphBuilder.isCallable(change.old?.kind ?? change.new?.kind) else { continue }
                let node = CallGraphNode.stableID(for: change)
                change.old.map { olds.append(($0, node)) }
                change.new.map { news.append(($0, node)) }
            }
        }
        base = SideCallables(olds)
        target = SideCallables(news)
        testOnlyTypes = containers.testOnly
    }

    /// Where each call in a callable change's base and target bodies goes, in source order. It reads each body's
    /// call sites, bound names and receivers once, and only once for both sides when they read alike.
    func callees(of change: EntityChange) -> (base: [Callee], target: [Callee]) {
        let after = change.new.flatMap { body(of: $0, side: .target) }
        var before: CallerBody?
        if let old = change.old {
            before = if let new = change.new, let after, readsAlike(old, new) {
                after
            } else {
                body(of: old, side: .base)
            }
        }
        return (
            change.old.flatMap { old in before.map { callees(in: $0, of: old, callables: base) } } ?? [],
            change.new.flatMap { new in after.map { callees(in: $0, of: new, callables: target) } } ?? []
        )
    }

    /// What one side of a callable's body says about its calls, or nil when its language is unknown.
    private func body(of entity: SourceEntity, side: MemberIndex.Side) -> CallerBody? {
        guard let language = SourceLanguage(path: entity.path) else { return nil }
        let sites = CallGraphBuilder.callSites(in: entity.body, language: language)
        return CallerBody(
            sites: sites,
            family: MemberFamily(language),
            isTest: SourcePathRole.isTest(entity.path),
            bound: sites.contains { $0.shape == .bare } ? Self.boundNames(of: entity, language: language) : [],
            reads: sites.contains(where: \.isMember) ? index.reads(of: entity, side: side) : nil,
            imports: index.imports(ofPath: entity.path, side: side)
        )
    }

    /// Whether the two sides of a callable read their calls alike: the same path, container, header, parameters and
    /// body text in files with the same imports, so that their call sites, bound names and receivers are the same,
    /// although the call sites' offsets are the target's.
    private func readsAlike(_ old: SourceEntity, _ new: SourceEntity) -> Bool {
        old.path == new.path && old.resolvedContainerPath == new.resolvedContainerPath
            && old.declarationHeader == new.declarationHeader && old.parameterNames == new.parameterNames
            && old.body.text == new.body.text
            && index.imports(ofPath: old.path, side: .base) == index.imports(ofPath: new.path, side: .target)
    }

    /// Where each call in a body goes, from one side of the callable whose body it is.
    private func callees(in facts: CallerBody, of entity: SourceEntity, callables: SideCallables) -> [Callee] {
        let caller = Caller(entity: entity, callables: callables, body: facts)
        return facts.sites.map { site in
            let resolved: Resolved? = switch site.shape {
            case .bare: resolveBare(site, for: caller)
            case let .member(offset, operand): resolveMember(site, at: offset, operand: operand, for: caller)
            case .implicitMember: nil
            }
            return resolved.map { .node($0.node, $0.resolution) } ?? .external(site.name)
        }
    }

    /// The names a caller binds, which a bare call then calls rather than a callable of the same name.
    static func boundNames(of entity: SourceEntity, language: SourceLanguage) -> Set<String> {
        MemberImplicitReads.boundNames(of: entity, language: language)
    }

    // MARK: Bare calls

    private func resolveBare(_ site: CallSite, for caller: Caller) -> Resolved? {
        let local = caller.localFunctions(named: site.name)
        if !local.isEmpty {
            return pick(local, for: site, as: .direct)
        }
        guard !caller.bound.contains(site.name) else { return nil }
        let named = caller.candidates(named: site.name)
        if caller.family == .swift {
            for container in caller.entity.resolvedContainerPath.reversed() {
                let members = named.filter { $0.container == container }
                if !members.isEmpty {
                    return pick(members, for: site, as: .receiver)
                }
            }
        }
        let free = named.filter { callable in
            guard callable.isFree else { return false }
            switch caller.family {
            case .swift: return true
            case .go: return Self.directory(of: callable.path) == Self.directory(of: caller.entity.path)
            case .python, .script: return callable.path == caller.entity.path || caller.imports.contains(site.name)
            }
        }
        return pick(free, for: site, as: .direct)
    }

    // MARK: Member calls

    private func resolveMember(_ site: CallSite, at offset: Int, operand: String?, for caller: Caller) -> Resolved? {
        guard let receiver = caller.reads?.receiverAt[offset] else { return nil }
        let named = caller.candidates(named: site.name)
        switch receiver {
        case let .type(type):
            return pick(named.filter { $0.container == type }, for: site, as: .receiver)
        case let .variable(variable):
            return resolveVariable(variable, among: named, site: site, for: caller)
        case .opaque:
            // A Go package or a Python module that the file imports.
            guard let operand, caller.family == .go || caller.family == .python, caller.imports.contains(operand)
            else { return nil }
            let functions = named.filter { callable in
                callable.isFree && Self.moduleName(of: callable.path, family: caller.family).map(String.init) == operand
            }
            return pick(functions, for: site, as: .direct)
        case .implicit:
            return nil
        }
    }

    /// The callable of the type named after the variable, or else of the only type that declares the member.
    private func resolveVariable(
        _ variable: String,
        among named: [Callable],
        site: CallSite,
        for caller: Caller
    ) -> Resolved? {
        let typed = named.filter { $0.container.map(MemberReferences.lowercasingFirst) == variable }
        if !typed.isEmpty {
            return pick(typed, for: site, as: .receiver)
        }
        // A variable named after a type is that type, which has no such callable.
        let type = variable.prefix(1).uppercased() + variable.dropFirst()
        if index.typeNames.declared[caller.family]?.contains(type) == true, caller.isVisible(type, in: testOnlyTypes) {
            return nil
        }
        guard !MemberIndex.isCommon(site.name) else { return nil }
        // The A3 boundary applies before the uniqueness test: a caller outside tests ignores the types that only test
        // paths declare.
        // swiftlint:disable:next todo
        // TODO(WU-1 merge): pass includingTests: caller.isTest, so declarations in test paths drop out one by one.
        let declaring = index.containers(declaring: site.name, family: caller.family)
            .filter { caller.isVisible($0, in: testOnlyTypes) }
        guard declaring.count == 1, let only = declaring.first else { return nil }
        return pick(named.filter { $0.container == only }, for: site, as: .name)
    }

    // MARK: Matching

    /// The only callable among the matches, or the only one whose Swift parameter labels the call's arguments
    /// match; nil when none or several remain.
    private func pick(_ matches: [Callable], for site: CallSite, as resolution: CallResolution) -> Resolved? {
        let nodes = Set(matches.map(\.node))
        if nodes.count == 1, let only = nodes.first {
            return (only, resolution)
        }
        guard nodes.count > 1, let labels = site.labels else { return nil }
        let labeled = Set(matches.filter { $0.labels.map(labels.matches) ?? false }.map(\.node))
        guard labeled.count == 1, let only = labeled.first else { return nil }
        return (only, resolution)
    }

    /// The directory of a path, or the empty string at the top level.
    static func directory(of path: String) -> Substring {
        path.lastIndex(of: "/").map { path[..<$0] } ?? ""
    }

    /// The name that importers give a Go package's directory or a Python module's file: the directory's last
    /// component, or the file name without its extension. Nil in the other families.
    static func moduleName(of path: String, family: MemberFamily) -> Substring? {
        switch family {
        case .go:
            return directory(of: path).split(separator: "/").last
        case .python:
            let name = path.split(separator: "/").last ?? ""
            return name.lastIndex(of: ".").map { name[..<$0] } ?? name
        case .swift, .script:
            return nil
        }
    }
}

// MARK: Callables

/// A callable that calls can resolve to, on one side.
private struct Callable {
    let node: StableID
    let path: String
    /// The type the callable is declared in, by its last name component.
    let container: String?
    /// Whether the callable is a function declared outside any type.
    let isFree: Bool
    let isTest: Bool
    /// A Swift callable's parameter labels.
    let labels: [String]?
}

/// One side's callables, by family and name, and the functions declared inside other callables.
private struct SideCallables {
    /// The callables that are not declared inside another callable, by family and name.
    private(set) var byName: [MemberFamily: [String: [Callable]]] = [:]
    /// The functions declared directly inside each callable, by the enclosing entity's ID and then by name.
    private(set) var locals: [StableID: [String: [Callable]]] = [:]
    /// The callable that each callable is declared directly inside, by entity ID.
    private(set) var encloser: [StableID: StableID] = [:]

    init(_ entries: [(entity: SourceEntity, node: StableID)]) {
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
            let callable = Callable(
                node: node,
                path: entity.path,
                container: entity.resolvedContainerPath.last,
                isFree: entity.kind == .function && entity.resolvedContainerPath.isEmpty,
                isTest: SourcePathRole.isTest(entity.path),
                labels: language == .swift ? CallGraphBuilder
                    .parameterLabels(ofQualifiedName: entity.qualifiedName) : nil
            )
            if let parent = encloser[entity.id] {
                locals[parent, default: [:]][entity.name, default: []].append(callable)
            } else {
                byName[MemberFamily(language), default: [:]][entity.name, default: []].append(callable)
            }
        }
    }
}

/// What one side of a callable's body says about its calls.
private struct CallerBody {
    let sites: [CallSite]
    let family: MemberFamily
    let isTest: Bool
    /// The names the entity binds, when it makes a bare call.
    let bound: Set<String>
    /// The entity's member reads, when it makes a member call.
    let reads: MemberReads?
    let imports: Set<String>
}

/// One side of a callable whose calls are being resolved, with that side's callables and what its body says.
private struct Caller {
    let entity: SourceEntity
    let callables: SideCallables
    let body: CallerBody

    var family: MemberFamily {
        body.family
    }

    var isTest: Bool {
        body.isTest
    }

    var bound: Set<String> {
        body.bound
    }

    var reads: MemberReads? {
        body.reads
    }

    var imports: Set<String> {
        body.imports
    }

    /// The side's callables of the caller's family with the name, other than those declared inside callables, and
    /// without those in test paths unless the caller is in one.
    func candidates(named name: String) -> [Callable] {
        let all = callables.byName[family]?[name] ?? []
        return isTest ? all : all.filter { !$0.isTest }
    }

    /// The functions with the name declared directly inside the caller or, failing that, inside the nearest
    /// callable around it that declares one.
    func localFunctions(named name: String) -> [Callable] {
        var scope: StableID? = entity.id
        while let current = scope {
            if let found = callables.locals[current]?[name], !found.isEmpty {
                return found
            }
            scope = callables.encloser[current]
        }
        return []
    }

    /// Whether a type can hold the caller's callee: any type for a test caller, and one declared outside test paths
    /// for any other.
    func isVisible(_ type: String, in testOnlyTypes: [MemberFamily: Set<String>]) -> Bool {
        isTest || testOnlyTypes[family]?.contains(type) != true
    }
}

/// The types that entities are or are declared in, by whether a test path or another path declares them.
private struct ContainerRoles {
    private var production: [MemberFamily: Set<String>] = [:]
    private var tests: [MemberFamily: Set<String>] = [:]

    mutating func insert(_ entity: SourceEntity) {
        guard let language = SourceLanguage(path: entity.path) else { return }
        let isType = entity.kind == .type || entity.kind == .typeExtension
        let container = isType
            ? entity.name.split(separator: ".").last.map(String.init) ?? entity.name
            : entity.resolvedContainerPath.last
        guard let container else { return }
        if SourcePathRole.isTest(entity.path) {
            tests[MemberFamily(language), default: []].insert(container)
        } else {
            production[MemberFamily(language), default: []].insert(container)
        }
    }

    /// The types that only test paths declare, or declare members in.
    var testOnly: [MemberFamily: Set<String>] {
        tests.reduce(into: [:]) { result, entry in
            result[entry.key] = entry.value.subtracting(production[entry.key] ?? [])
        }
    }
}
