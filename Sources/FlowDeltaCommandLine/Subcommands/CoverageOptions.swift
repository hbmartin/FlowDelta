@preconcurrency import ArgumentParser
import FlowDeltaCore
import Foundation

/// A coverage file format `--coverage-format` names.
enum CoverageFormatArgument: String, CaseIterable, ExpressibleByArgument {
    /// An lcov tracefile.
    case lcov
    /// A Go coverage profile, as `go test -coverprofile` writes it.
    case go

    var format: CoverageFormat {
        switch self {
        case .lcov: .lcov
        case .go: .goCoverProfile
        }
    }

    /// Help shows the spelling `--coverage-format` accepts rather than the Swift case name.
    var defaultValueDescription: String {
        rawValue
    }
}

/// Test coverage to apply to a report: `--coverage`, `--coverage-format` and `--coverage-root`.
struct CoverageOptions: ParsableArguments {
    @Option(
        name: .long,
        parsing: .singleValue,
        help: ArgumentHelp(
            "Read test coverage from this lcov tracefile or Go coverage profile. Repeatable; the files merge.",
            valueName: "file"
        )
    )
    var coverage: [String] = []

    @Option(name: .long, help: "Format of every --coverage file: lcov or go (default: detected per file).")
    var coverageFormat: CoverageFormatArgument?

    @Option(
        name: .long,
        help: ArgumentHelp(
            """
            The prefix coverage paths carry before repository-relative paths: the checkout's directory, for \
            absolute paths, or a Go module path. A path starting with /, . or ~ is made absolute.
            """,
            valueName: "dir"
        )
    )
    var coverageRoot: String?

    func validate() throws {
        if coverage.isEmpty, coverageFormat != nil || coverageRoot != nil {
            throw ValidationError("--coverage-format and --coverage-root apply to --coverage files, so give one.")
        }
    }

    /// Whether any coverage file was given.
    var isEmpty: Bool {
        coverage.isEmpty
    }

    /// The coverage of `report`'s changes that `noise` shows, and the records it was made from, or nil without
    /// `--coverage`. Paths resolve in `context`'s current directory.
    func coverage(
        for report: RevisionFlowDeltaReport,
        noise: FlowNoisePolicy,
        context: CommandContext
    ) throws -> (report: FlowCoverageReport, data: CoverageData)? {
        guard !coverage.isEmpty else { return nil }
        let data = try CoverageData(files: coverage.flatMap { try records(in: $0, context: context).files })
        let options = FlowCoverageOptions(root: root(context: context), noise: noise)
        return (FlowCoverageReport(report: report, coverage: data, options: options), data)
    }

    /// The records of the coverage file at `path`.
    private func records(in path: String, context: CommandContext) throws -> CoverageData {
        let url = context.fileURL(path)
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw CoverageInputError(path: path, reason: error.localizedDescription)
        }
        do {
            return try coverageFormat.map { try $0.format.parse(text) } ?? CoverageFormat.parse(detecting: text)
        } catch let error as CoverageParseError {
            throw CoverageInputError(path: path, reason: error.description)
        }
    }

    /// `--coverage-root`, made absolute when it is a file path rather than a Go module path.
    private func root(context: CommandContext) -> String? {
        guard let coverageRoot else { return nil }
        guard coverageRoot.hasPrefix("/") || coverageRoot.hasPrefix(".") || coverageRoot.hasPrefix("~") else {
            return coverageRoot
        }
        return context.fileURL(coverageRoot, isDirectory: true).path
    }
}

/// Why a coverage file could not be read.
struct CoverageInputError: Error, Equatable, CustomStringConvertible {
    let path: String
    let reason: String

    var description: String {
        "Could not read the coverage file \(path): \(reason)"
    }
}
