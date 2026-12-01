import FlowDeltaCore

/// Resolves per-occurrence bindings and the lexical ancestors of their nominal declarations.
struct SwiftExtensionScopes {
    typealias Location = SwiftExtensionBinding.Location

    struct NominalMatch {
        let location: Location
        let isExplicit: Bool
    }

    private(set) var files: [String: TypeScopeFacts]
    private var nominalOffsetsByName: [String: [String: [Int]]]
    private let bindings: [Location: Set<Location>]
    private(set) var verifiedPaths: Set<String>
    private var resolving: Set<Location> = []
    private var resolved: [Location: Inheritance] = [:]

    init(
        files: [String: TypeScopeFacts],
        bindings: [SwiftExtensionBinding] = [],
        verifiedPaths: Set<String> = []
    ) {
        self.files = files
        nominalOffsetsByName = files.compactMapValues(Self.nominalOffsets)
        self.verifiedPaths = verifiedPaths
        self.bindings = Dictionary(grouping: bindings, by: \.extensionLocation)
            .mapValues { Set($0.map(\.nominalDeclaration)) }
    }

    var changedBodyExtensions: [Location] {
        let locations = files.flatMap { path, facts in
            facts.bodies.values.compactMap { scope in
                scope.enclosingExtension.map { Location(path: path, utf8Offset: $0) }
            }
        }
        return Set(locations).sorted { ($0.path, $0.utf8Offset) < ($1.path, $1.utf8Offset) }
    }

    mutating func addVerifiedFile(_ facts: TypeScopeFacts, at path: String) {
        files[path] = facts
        nominalOffsetsByName[path] = Self.nominalOffsets(in: facts)
        verifiedPaths.insert(path)
    }

    /// Matches an extension before its nominal file is loaded. An explicit match must still be verified there.
    func nominalMatch(for extensionLocation: Location) -> NominalMatch? {
        guard let file = files[extensionLocation.path],
              let occurrence = file.extensions[extensionLocation.utf8Offset]
        else { return nil }
        if let explicit = bindings[extensionLocation] {
            guard explicit.count == 1, let nominal = explicit.first, verifiedPaths.contains(extensionLocation.path)
            else { return nil }
            return NominalMatch(location: nominal, isExplicit: true)
        }
        guard !occurrence.isConditional,
              let offsets = nominalOffsetsByName[extensionLocation.path]?[occurrence.name],
              offsets.count == 1, let offset = offsets.first, file.nominals[offset]?.isConditional == false
        else { return nil }
        return NominalMatch(location: Location(path: extensionLocation.path, utf8Offset: offset), isExplicit: false)
    }

    func enclosingExtension(for nominal: NominalMatch) -> Location? {
        guard let offset = scope(for: nominal)?.enclosingExtension else { return nil }
        return Location(path: nominal.location.path, utf8Offset: offset)
    }

    mutating func parameters(for scope: LexicalTypeScope, in path: String) -> Set<String> {
        guard let offset = scope.enclosingExtension,
              case let .parameters(inherited) = inheritedParameters(at: Location(path: path, utf8Offset: offset))
        else { return scope.parameters }
        return scope.parameters.union(inherited)
    }

    private mutating func inheritedParameters(at location: Location) -> Inheritance {
        if let cached = resolved[location] {
            return cached
        }
        guard resolving.insert(location).inserted else { return .cycle }
        let result = resolveInheritance(at: location)
        resolving.remove(location)
        resolved[location] = result
        return result
    }

    private mutating func resolveInheritance(at location: Location) -> Inheritance {
        guard let nominal = nominalMatch(for: location), let scope = scope(for: nominal) else { return .unavailable }
        guard let offset = scope.enclosingExtension else { return .parameters(scope.parameters) }

        switch inheritedParameters(at: Location(path: nominal.location.path, utf8Offset: offset)) {
        case let .parameters(enclosing): return .parameters(scope.parameters.union(enclosing))
        case .unavailable: return nominal.isExplicit ? .parameters(scope.parameters) : .unavailable
        case .cycle: return .cycle
        }
    }

    private func scope(for nominal: NominalMatch) -> LexicalTypeScope? {
        let location = nominal.location
        guard !nominal.isExplicit || verifiedPaths.contains(location.path) else { return nil }
        return files[location.path]?.nominals[location.utf8Offset]?.scope
    }

    private static func nominalOffsets(in facts: TypeScopeFacts) -> [String: [Int]]? {
        guard !facts.extensions.isEmpty else { return nil }
        return Dictionary(grouping: facts.nominals, by: { $0.value.name }).mapValues { $0.map(\.key) }
    }

    private enum Inheritance {
        case parameters(Set<String>)
        case unavailable
        case cycle
    }
}
