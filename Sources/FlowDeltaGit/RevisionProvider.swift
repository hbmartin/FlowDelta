import FlowDeltaCore
import Foundation

public protocol RevisionProvider: Sendable {
    func comparison(
        repositoryURL: URL,
        base: String,
        target: String,
        limits: AnalysisLimits
    ) async throws -> RevisionComparison
}

public extension RevisionProvider {
    func comparison(
        repositoryURL: URL,
        base: String,
        target: String
    ) async throws -> RevisionComparison {
        try await comparison(
            repositoryURL: repositoryURL,
            base: base,
            target: target,
            limits: .default
        )
    }
}

/// A revision provider that also compares merge bases, the index and the working tree.
///
/// It refines `RevisionProvider`, so providers that only compare commits keep conforming unchanged.
public protocol RevisionSpecProvider: RevisionProvider {
    func comparison(
        repositoryURL: URL,
        spec: RevisionSpec,
        limits: AnalysisLimits
    ) async throws -> RevisionComparison
}

public extension RevisionSpecProvider {
    func comparison(repositoryURL: URL, spec: RevisionSpec) async throws -> RevisionComparison {
        try await comparison(repositoryURL: repositoryURL, spec: spec, limits: .default)
    }
}
