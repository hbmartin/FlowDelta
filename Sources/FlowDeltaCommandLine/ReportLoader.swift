import FlowDeltaCore
import FlowDeltaExport
import Foundation

/// Reads a report that an earlier `--format json` run wrote, in either JSON shape: the bare report, or the report
/// and its walkthrough.
struct ReportLoader {
    let context: CommandContext

    /// The full report at `path`. A summary (`--json-detail summary`) throws ``ReportLoaderError/summary(path:)``.
    func load(_ path: String) throws -> RevisionFlowDeltaReport {
        try load(path, allowingSummary: false)
    }

    /// The full report at `path`, or when `allowingSummary`, a summary as `FlowDeltaJSONSummary.report` reads it
    /// back: good for the table and the gate only. A summary throws ``ReportLoaderError/summary(path:)`` otherwise.
    func load(_ path: String, allowingSummary: Bool) throws -> RevisionFlowDeltaReport {
        let data: Data
        do {
            data = try Data(contentsOf: context.fileURL(path))
        } catch {
            throw ReportLoaderError.unreadable(path: path, reason: error.localizedDescription)
        }
        do {
            return try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: data).report
        } catch FlowDeltaJSONDetailError.summary {
            guard allowingSummary else { throw ReportLoaderError.summary(path: path) }
            do {
                return try JSONDecoder().decode(FlowDeltaJSONSummary.self, from: data).report
            } catch {
                throw ReportLoaderError.invalid(path: path, reason: Self.reason(error))
            }
        } catch {
            throw ReportLoaderError.invalid(path: path, reason: Self.reason(error))
        }
    }

    /// A short reason for a decoding failure: where in the JSON it failed and why.
    private static func reason(_ error: any Error) -> String {
        let context: DecodingError.Context
        switch error as? DecodingError {
        case let .dataCorrupted(found)?, let .keyNotFound(_, found)?, let .typeMismatch(_, found)?,
             let .valueNotFound(_, found)?:
            context = found
        default:
            return error.localizedDescription
        }
        let path = context.codingPath.map(\.stringValue).joined(separator: ".")
        return path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)"
    }
}

/// The reason a saved report could not be loaded.
enum ReportLoaderError: Error, Equatable, CustomStringConvertible {
    case unreadable(path: String, reason: String)
    case invalid(path: String, reason: String)
    /// The report is a summary, and the command needs the full report.
    case summary(path: String)

    var description: String {
        switch self {
        case let .unreadable(path, reason):
            "Could not read the report \(path): \(reason)"
        case let .invalid(path, reason):
            "\(path) is not a FlowDelta JSON report: \(reason)"
        case let .summary(path):
            """
            \(path) is a summary report (--json-detail summary), which has no flow graphs, syntax or sources. From \
            a summary, analyze --report writes only table output, with --noise show-all and without --walkthrough, \
            --paths or --coverage, and checks --fail-on. Other formats, those options, other --noise policies, and \
            the explain, paths, interdiff and stack commands need a report saved with --json-detail full.
            """
        }
    }
}
