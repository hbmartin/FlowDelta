import CryptoKit
import FlowDeltaCore
import FlowDeltaParse
import Foundation
import OSLog
import Synchronization

typealias TypeScopesByBody = [StableID: Set<String>]

struct TypeScopeRequest {
    private static let logger = Logger(subsystem: "com.flowdelta", category: "Concerns")

    let snapshot: SourceSnapshot
    var bodies: Set<StableID> = []

    static func forChangedTargets(in report: RevisionFlowDeltaReport) -> [String: TypeScopeRequest] {
        var requests: [String: TypeScopeRequest] = [:]
        for file in report.files {
            guard let snapshot = file.comparison.new, TypeParameterScope.supports(snapshot.language) else { continue }
            let bodies = file.entityChanges.filter { $0.kind != .unchanged }.compactMap { $0.new?.body.id }
            if !bodies.isEmpty {
                requests[snapshot.path, default: TypeScopeRequest(snapshot: snapshot)].bodies.formUnion(bodies)
            }
        }
        return requests
    }

    func resolve(in root: SyntaxNode?) -> TypeScopesByBody {
        let scopes = root
            .map { TypeParameterScope.enclosingParameters(for: bodies, in: $0, language: snapshot.language) }
            ?? [:]
        if scopes.count < bodies.count {
            Self.logger.debug(
                "Type scope unavailable for \(bodies.count - scopes.count) declarations in \(snapshot.path)"
            )
        }
        return scopes
    }
}

/// Caches only scope information so regrouping can still use the report's current call graph.
final class TypeScopeCache: Sendable {
    private static let logger = Logger(subsystem: "com.flowdelta", category: "Concerns")
    private let entries = Mutex<[Entry]>([])
    private let parse: @Sendable (SourceSnapshot) throws -> SyntaxTree

    init(parse: @escaping @Sendable (SourceSnapshot) throws -> SyntaxTree) {
        self.parse = parse
    }

    func resolve(_ request: TypeScopeRequest) -> TypeScopesByBody {
        let key = Key(request)
        if let scopes = entries.withLock({ $0.first { $0.key == key }?.scopes }) {
            return scopes
        }
        let scopes: TypeScopesByBody
        do {
            scopes = try request.resolve(in: parse(request.snapshot).root)
        } catch {
            Self.logger.warning(
                "Could not parse \(request.snapshot.path) for type scopes: \(String(describing: error))"
            )
            scopes = [:]
        }
        entries.withLock { entries in
            guard !entries.contains(where: { $0.key == key }) else { return }
            if entries.count >= 16 {
                entries.removeFirst()
            }
            entries.append(Entry(key: key, scopes: scopes))
        }
        return scopes
    }

    private struct Key: Equatable {
        let path: String
        let revision: RevisionIdentity
        let language: SourceLanguage
        let source: SHA256.Digest
        let bodies: Set<StableID>

        init(_ request: TypeScopeRequest) {
            path = request.snapshot.path
            revision = request.snapshot.revision
            language = request.snapshot.language
            source = SHA256.hash(data: Data(request.snapshot.text.utf8))
            bodies = request.bodies
        }
    }

    private struct Entry {
        let key: Key
        let scopes: TypeScopesByBody
    }
}
