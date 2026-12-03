@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import XCTest

/// One file of a two-revision fixture.
typealias MemberSource = (path: String, language: SourceLanguage, old: String, new: String)

extension XCTestCase {
    /// The analyzed report of fixture files that change between a base and a target.
    func analyzeMembers(_ sources: [MemberSource]) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: base,
            target: target,
            files: sources.map { source in
                FileComparison(
                    old: SourceSnapshot(path: source.path, revision: base, language: source.language, text: source.old),
                    new: SourceSnapshot(
                        path: source.path,
                        revision: target,
                        language: source.language,
                        text: source.new
                    )
                )
            }
        ))
    }

    /// The ID of the changed entity with the name.
    func changedEntityID(_ name: String, in report: RevisionFlowDeltaReport) throws -> StableID {
        try XCTUnwrap(
            report.entityChanges.first { $0.kind != .unchanged && ($0.new ?? $0.old)?.name == name }?.entityID,
            name
        )
    }

    /// The ID of the changed entity with the name whose container path, joined with dots, is `container`, such as
    /// `State` in `FeatureA`.
    func changedEntityID(_ name: String, in container: String, of report: RevisionFlowDeltaReport) throws -> StableID {
        try XCTUnwrap(
            report.entityChanges.first { change in
                guard change.kind != .unchanged, let entity = change.new ?? change.old else { return false }
                return entity.name == name && entity.resolvedContainerPath.joined(separator: ".") == container
            }?.entityID,
            "\(container).\(name)"
        )
    }
}
