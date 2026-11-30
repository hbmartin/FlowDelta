import FlowDeltaCore
import FlowDeltaParse
import Foundation
import OSLog
import Synchronization

struct TypeScopeInputs: Equatable {
    fileprivate static let logger = Logger(subsystem: "com.flowdelta", category: "Concerns")

    let snapshots: [String: SourceSnapshot]
    private let bodies: [String: Set<StableID>]
    private let swiftNominals: [String: SwiftNominal]

    init(files: [FileFlowDelta]) {
        var targets: [String: SourceSnapshot] = [:]
        var bodies: [String: Set<StableID>] = [:]
        var extensions: Set<String> = []
        var nominals: [String: [SwiftNominal]] = [:]
        for file in files {
            guard let snapshot = file.comparison.new, TypeParameterScope.supports(snapshot.language) else { continue }
            targets[snapshot.path] = snapshot
            let changed = file.entityChanges.filter { $0.kind != .unchanged }.compactMap(\.new)
            if !changed.isEmpty {
                bodies[snapshot.path, default: []].formUnion(changed.map(\.body.id))
            }
            guard snapshot.language == .swift else { continue }
            for change in file.entityChanges {
                guard let entity = change.new else { continue }
                switch entity.kind {
                case .type:
                    let name = TypeParameterScope.swiftQualifiedName(entity.qualifiedName)
                    nominals[name, default: []].append(SwiftNominal(path: snapshot.path, body: entity.body.id))
                case .typeExtension:
                    if changed.contains(where: {
                        entity.range.start <= $0.range.start && $0.range.end <= entity.range.end
                    }) {
                        extensions.insert(TypeParameterScope.swiftQualifiedName(entity.qualifiedName))
                    }
                default:
                    break
                }
            }
        }
        let swiftNominals = nominals.compactMapValues { candidates in
            candidates.count == 1 ? candidates.first : nil
        }.filter { extensions.contains($0.key) }
        let needed = Set(bodies.keys).union(swiftNominals.values.map(\.path))
        snapshots = targets.filter { needed.contains($0.key) }
        self.bodies = bodies
        self.swiftNominals = swiftNominals
    }

    func resolve(in roots: [String: SyntaxNode]) -> ConcernTypeScopes {
        let swiftExtensionParameters = extensionParameters(in: roots)
        return bodies.reduce(into: [:]) { scopesByPath, entry in
            let (path, ids) = entry
            guard let snapshot = snapshots[path] else { return }
            let scopes = roots[path].map {
                TypeParameterScope.enclosingParameters(
                    for: ids, in: $0, language: snapshot.language, swiftExtensionParameters: swiftExtensionParameters
                )
            } ?? [:]
            if scopes.count < ids.count {
                Self.logger.debug(
                    "Type scope unavailable for \(ids.count - scopes.count) declarations in \(Self.logPath(path), privacy: .public)"
                )
            }
            scopesByPath[path] = Dictionary(uniqueKeysWithValues: scopes.map { ($0.key.rawValue, $0.value.sorted()) })
        }
    }

    static func == (lhs: TypeScopeInputs, rhs: TypeScopeInputs) -> Bool {
        guard lhs.bodies == rhs.bodies, lhs.swiftNominals == rhs.swiftNominals,
              lhs.snapshots.count == rhs.snapshots.count
        else { return false }
        return lhs.snapshots.allSatisfy { path, snapshot in
            guard let other = rhs.snapshots[path] else { return false }
            return snapshot.revision == other.revision && snapshot.language == other.language
                && snapshot.text.utf8.elementsEqual(other.text.utf8)
        }
    }

    fileprivate static func logPath(_ path: String) -> String {
        path.hasPrefix("/") ? (path as NSString).lastPathComponent : path
    }

    private func extensionParameters(in roots: [String: SyntaxNode]) -> [String: Set<String>] {
        let byPath = Dictionary(grouping: swiftNominals, by: { $0.value.path })
        var parameters: [String: Set<String>] = [:]
        for (path, entries) in byPath {
            guard let root = roots[path] else { continue }
            let scopes = TypeParameterScope.enclosingParameters(
                for: Set(entries.map(\.value.body)), in: root, language: .swift
            )
            for (name, nominal) in entries {
                parameters[name] = scopes[nominal.body]
            }
        }
        return parameters
    }

    private struct SwiftNominal: Equatable {
        let path: String
        let body: StableID
    }
}

/// Keeps the most recent legacy report's scopes together so a pass cannot evict its own files.
final class TypeScopeCache: Sendable {
    private let entry = Mutex<Entry?>(nil)
    private let parse: @Sendable (SourceSnapshot) throws -> SyntaxTree

    init(parse: @escaping @Sendable (SourceSnapshot) throws -> SyntaxTree) {
        self.parse = parse
    }

    func resolve(_ inputs: TypeScopeInputs) -> ConcernTypeScopes {
        if let cached = entry.withLock({ $0 }), cached.inputs == inputs {
            return cached.scopes
        }
        let roots = inputs.snapshots.compactMapValues(parseRoot)
        let scopes = inputs.resolve(in: roots)
        entry.withLock { $0 = Entry(inputs: inputs, scopes: scopes) }
        return scopes
    }

    private func parseRoot(_ snapshot: SourceSnapshot) -> SyntaxNode? {
        do {
            return try parse(snapshot).root
        } catch let error as SourceSyntaxParserError {
            TypeScopeInputs.logger.warning(
                "Could not parse \(TypeScopeInputs.logPath(snapshot.path), privacy: .public) for type scopes: \(String(describing: error), privacy: .public)"
            )
        } catch {
            TypeScopeInputs.logger.warning(
                "Could not parse \(TypeScopeInputs.logPath(snapshot.path), privacy: .public) for type scopes: \(String(describing: error), privacy: .private)"
            )
        }
        return nil
    }

    private struct Entry {
        let inputs: TypeScopeInputs
        let scopes: ConcernTypeScopes
    }
}
