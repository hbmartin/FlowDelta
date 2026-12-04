@testable import FlowDeltaAnalysis
@testable import FlowDeltaCore
import Foundation
import XCTest

/// One file of a two-revision fixture.
typealias MemberSource = (path: String, language: SourceLanguage, old: String, new: String)

extension XCTestCase {
    /// The analyzed report of fixture files that change between a base and a target.
    func analyzeMembers(
        _ sources: [MemberSource], goPackages: [String: String] = [:]
    ) throws -> RevisionFlowDeltaReport {
        let base = RevisionIdentity("base")
        let target = RevisionIdentity("target")
        return try FlowDeltaAnalyzer().analyze(RevisionComparison(
            base: base,
            target: target,
            files: sources.map { source in
                FileComparison(
                    old: SourceSnapshot(
                        path: source.path,
                        revision: base,
                        language: source.language,
                        text: source.old,
                        goPackageImportPath: goPackages[source.path]
                    ),
                    new: SourceSnapshot(
                        path: source.path,
                        revision: target,
                        language: source.language,
                        text: source.new,
                        goPackageImportPath: goPackages[source.path]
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

    /// How many times longer the work that `prepare` returns for an input of `size` takes on an input sixteen times
    /// as large: about 16 for linear work, and over 100 for quadratic work at the sizes the tests use. Each size
    /// counts its fastest of five runs after a warm-up run, in the CPU time of the calling thread, so the time that a
    /// loaded machine gives other threads counts toward neither size; `prepare` itself is not timed.
    func growth(from size: Int, _ prepare: (Int) throws -> () -> Void) throws -> Double {
        func fastest(_ size: Int) throws -> Double {
            let work = try prepare(size)
            work()
            let durations = (0 ..< 5).map { _ in
                let start = threadTime()
                work()
                return threadTime() - start
            }
            return durations.min() ?? 0
        }
        let small = try fastest(size)
        return try fastest(size * 16) / max(small, 1e-6)
    }

    /// The CPU time that the calling thread has run for, in seconds.
    private func threadTime() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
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
