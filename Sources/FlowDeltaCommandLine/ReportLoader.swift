import FlowDeltaCore
import FlowDeltaExport
import Foundation

/// Reads a report that an earlier `--format json` run wrote, in either JSON shape: the bare report, or the report
/// and its walkthrough.
struct ReportLoader {
    let context: CommandContext

    func load(_ path: String) throws -> RevisionFlowDeltaReport {
        let data: Data
        do {
            data = try Data(contentsOf: context.fileURL(path))
        } catch {
            throw ReportLoaderError.unreadable(path: path, reason: error.localizedDescription)
        }
        do {
            return try JSONDecoder().decode(FlowDeltaJSONDocument.self, from: data).report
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

    var description: String {
        switch self {
        case let .unreadable(path, reason):
            "Could not read the report \(path): \(reason)"
        case let .invalid(path, reason):
            "\(path) is not a FlowDelta JSON report: \(reason)"
        }
    }
}
