import FlowDeltaCore

/// Resolves per-occurrence bindings and the lexical ancestors of their nominal declarations. Files are keyed by the
/// bytes of their paths, so two files whose paths differ only in how an accent is composed keep their own facts.
struct SwiftExtensionScopes {
    typealias Location = SwiftExtensionBinding.Location

    struct NominalMatch {
        let location: Location
        let isExplicit: Bool
    }

    private(set) var files: [ExactPath: TypeScopeFacts]
    private var nominalOffsetsByName: [ExactPath: [String: [Int]]]
    private let bindings: [Location: Set<Location>]
    private(set) var verifiedPaths: Set<ExactPath>
    private var resolved: [Location: Set<String>] = [:]
    private var cyclicNominals: Set<Location> = []

    init(
        files: [ExactPath: TypeScopeFacts],
        bindings: [SwiftExtensionBinding] = [],
        verifiedPaths: Set<ExactPath> = []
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
                scope.enclosingExtension.map { Location(path: path.path, utf8Offset: $0) }
            }
        }
        return Set(locations).sorted {
            (ExactPath($0.path), $0.utf8Offset) < (ExactPath($1.path), $1.utf8Offset)
        }
    }

    mutating func addVerifiedFile(_ facts: TypeScopeFacts, at path: ExactPath) {
        files[path] = facts
        nominalOffsetsByName[path] = Self.nominalOffsets(in: facts)
        verifiedPaths.insert(path)
    }

    /// Matches an extension before its nominal file is loaded. An explicit match must still be verified there.
    func nominalMatch(for extensionLocation: Location) -> NominalMatch? {
        guard let file = files[ExactPath(extensionLocation.path)],
              let occurrence = file.extensions[extensionLocation.utf8Offset]
        else { return nil }
        if let explicit = bindings[extensionLocation] {
            guard explicit.count == 1, let nominal = explicit.first,
                  verifiedPaths.contains(ExactPath(extensionLocation.path))
            else { return nil }
            return NominalMatch(location: nominal, isExplicit: true)
        }
        guard let offsets = nominalOffsetsByName[ExactPath(extensionLocation.path)]?[occurrence.name] else {
            return nil
        }
        let candidates = offsets.filter { offset in
            guard let nominal = file.nominals[offset] else { return false }
            let firstDifference = zip(nominal.branches, occurrence.branches).first { $0 != $1 }
            // Divergent arms of the same directive cannot both be active.
            return firstDifference.map { $0.directiveOffset != $1.directiveOffset } ?? true
        }
        guard candidates.count == 1, let offset = candidates.first,
              let nominal = file.nominals[offset], occurrence.branches.starts(with: nominal.branches)
        else { return nil }
        return NominalMatch(location: Location(path: extensionLocation.path, utf8Offset: offset), isExplicit: false)
    }

    func enclosingExtension(for nominal: NominalMatch) -> Location? {
        guard let offset = scope(for: nominal)?.enclosingExtension else { return nil }
        return Location(path: nominal.location.path, utf8Offset: offset)
    }

    mutating func parameters(for scope: LexicalTypeScope, in path: String) -> Set<String> {
        guard let offset = scope.enclosingExtension else { return scope.parameters }
        return scope.parameters.union(inheritedParameters(at: Location(path: path, utf8Offset: offset)))
    }

    private mutating func inheritedParameters(at location: Location) -> Set<String> {
        var chain: [InheritanceStep] = []
        var positions: [Location: Int] = [:]
        var next = location
        while resolved[next] == nil {
            if let cycleStart = positions[next] {
                // A direct binding to a nominal on the cycle is also unusable.
                for step in chain[cycleStart...] {
                    cyclicNominals.insert(step.nominal)
                    resolved[step.occurrence] = []
                }
                chain.removeSubrange(cycleStart...)
                break
            }
            guard let nominal = nominalMatch(for: next), let scope = scope(for: nominal) else {
                resolved[next] = []
                break
            }
            guard let offset = scope.enclosingExtension else {
                resolved[next] = scope.parameters
                break
            }
            positions[next] = chain.count
            chain.append(InheritanceStep(occurrence: next, nominal: nominal.location, parameters: scope.parameters))
            next = Location(path: nominal.location.path, utf8Offset: offset)
        }
        var inherited = resolved[next] ?? []
        for step in chain.reversed() {
            inherited = cyclicNominals.contains(step.nominal) ? [] : step.parameters.union(inherited)
            resolved[step.occurrence] = inherited
        }
        return inherited
    }

    private func scope(for nominal: NominalMatch) -> LexicalTypeScope? {
        let location = nominal.location
        guard !nominal.isExplicit || verifiedPaths.contains(ExactPath(location.path)) else { return nil }
        return files[ExactPath(location.path)]?.nominals[location.utf8Offset]?.scope
    }

    private static func nominalOffsets(in facts: TypeScopeFacts) -> [String: [Int]]? {
        guard !facts.extensions.isEmpty else { return nil }
        return Dictionary(grouping: facts.nominals, by: { $0.value.name }).mapValues { $0.map(\.key) }
    }

    private struct InheritanceStep {
        let occurrence: Location
        let nominal: Location
        let parameters: Set<String>
    }
}
