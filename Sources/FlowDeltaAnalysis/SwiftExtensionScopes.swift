import FlowDeltaCore

/// Resolves per-occurrence bindings and the lexical ancestors of their nominal declarations.
struct SwiftExtensionScopes {
    private typealias Location = SwiftExtensionBinding.Location

    private let files: [String: TypeScopeFacts]
    private let nominalOffsetsByName: [String: [String: [Int]]]
    private let bindings: [Location: Set<Location>]
    private let verifiedPaths: Set<String>
    private var checked: Set<Location> = []
    private var resolved: [Location: Set<String>] = [:]

    init(files: [String: TypeScopeFacts], bindings: [SwiftExtensionBinding], verifiedPaths: Set<String>) {
        self.files = files
        nominalOffsetsByName = files.compactMapValues { facts in
            guard !facts.extensions.isEmpty else { return nil }
            return Dictionary(grouping: facts.nominals, by: { $0.value.name }).mapValues { $0.map(\.key) }
        }
        self.verifiedPaths = verifiedPaths
        self.bindings = Dictionary(grouping: bindings, by: \.extensionLocation)
            .mapValues { Set($0.map(\.nominalDeclaration)) }
    }

    mutating func parameters(for scope: LexicalTypeScope, in path: String) -> Set<String> {
        guard let offset = scope.enclosingExtension,
              let inherited = inheritedParameters(at: Location(path: path, utf8Offset: offset))
        else { return scope.parameters }
        return scope.parameters.union(inherited)
    }

    private mutating func inheritedParameters(at location: Location) -> Set<String>? {
        // Insert before following dependencies so a cycle stays unresolved.
        guard checked.insert(location).inserted else { return resolved[location] }
        guard let nominal = nominalLocation(for: location),
              let scope = files[nominal.path]?.nominals[nominal.utf8Offset]?.scope
        else { return nil }
        var parameters = scope.parameters
        if let offset = scope.enclosingExtension {
            guard let enclosing = inheritedParameters(at: Location(path: nominal.path, utf8Offset: offset)) else {
                return nil
            }
            parameters.formUnion(enclosing)
        }
        resolved[location] = parameters
        return parameters
    }

    private func nominalLocation(for extensionLocation: Location) -> Location? {
        guard let file = files[extensionLocation.path],
              let occurrence = file.extensions[extensionLocation.utf8Offset]
        else { return nil }
        if let explicit = bindings[extensionLocation] {
            guard explicit.count == 1, let nominal = explicit.first,
                  verifiedPaths.contains(extensionLocation.path), verifiedPaths.contains(nominal.path)
            else { return nil }
            return nominal
        }
        guard !occurrence.isConditional else { return nil }
        guard let offsets = nominalOffsetsByName[extensionLocation.path]?[occurrence.name],
              offsets.count == 1, let offset = offsets.first, file.nominals[offset]?.isConditional == false
        else { return nil }
        return Location(path: extensionLocation.path, utf8Offset: offset)
    }
}
