@preconcurrency import ArgumentParser
import FlowDeltaAnalysis
import FlowDeltaCore
import FlowDeltaExport
import FlowDeltaSCIP
import Foundation

/// SCIP indexes to enrich a report's call graph with: `--scip` and `--scip-root`.
struct SCIPOptions: ParsableArguments {
    @Option(
        name: .long,
        parsing: .singleValue,
        help: ArgumentHelp(
            """
            Enrich the call graph with this SCIP index of the target revision, such as scip-go or \
            rust-analyzer scip writes. Repeatable.
            """,
            valueName: "file"
        )
    )
    var scip: [String] = []

    @Option(
        name: .long,
        help: ArgumentHelp(
            "The repository directory that every --scip index's paths are relative to (default: its root).",
            valueName: "dir"
        )
    )
    var scipRoot: String?

    func validate() throws {
        if scip.isEmpty, scipRoot != nil {
            throw ValidationError("--scip-root applies to --scip indexes, so give one.")
        }
    }

    var isEmpty: Bool {
        scip.isEmpty
    }

    /// `report` with its call graph enriched by the indexes, read against the target text of its files; the report
    /// itself without `--scip`. Each document an index leaves unread is a warning on standard error.
    func enriching(_ report: RevisionFlowDeltaReport, context: CommandContext) throws -> RevisionFlowDeltaReport {
        guard !scip.isEmpty, let graph = report.callGraph else { return report }
        let root = scipRoot ?? ""
        let indexes = try scip.map { path in
            do {
                return try SCIPCallGraphEnricher.Index(data: Data(contentsOf: context.fileURL(path)), root: root)
            } catch {
                throw SCIPInputError(path: path, reason: error.localizedDescription)
            }
        }
        var sources: [String: String] = [:]
        for file in report.files {
            if let new = file.comparison.new {
                sources[new.path] = new.text
            }
        }
        let enrichment: SCIPCallGraphEnricher.Enrichment
        do {
            enrichment = try SCIPCallGraphEnricher(indexes: indexes, sources: sources).enrichment(of: graph)
        } catch {
            throw SCIPInputError(path: scip.joined(separator: ", "), reason: error.localizedDescription)
        }
        for skipped in enrichment.skippedDocuments {
            let reason = switch skipped.reason {
            case .stale: "its text differs from the indexed text"
            case .missingSource: "the report has no target text for it"
            case .unsupportedLanguage: "only Go and Rust documents are read"
            }
            let message = "warning: --scip skipped \(skipped.path): \(reason)."
            try? context.standardError.write(TextTable.escapingControlCharacters(message) + "\n")
        }
        guard enrichment.graph != graph else { return report }
        let enriched = try report.enrichingCallGraph(using: EnrichedCallGraph(graph: enrichment.graph), sourceFiles: [])
        return try enriched.with(concerns: HeuristicConcernGrouper().regroupedConcerns(for: enriched))
    }
}

/// The graph an enrichment already made, given as an enricher.
private struct EnrichedCallGraph: CallGraphEnriching {
    let graph: CallGraph

    func enrich(_: CallGraph, sourceFiles _: [String]) -> CallGraph {
        graph
    }
}

/// Why a SCIP index could not be read.
struct SCIPInputError: Error, Equatable, CustomStringConvertible {
    let path: String
    let reason: String

    var description: String {
        "Could not read the SCIP index \(path): \(reason)"
    }
}
