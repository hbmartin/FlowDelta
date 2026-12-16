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
        parsing: .singleValue,
        help: ArgumentHelp(
            """
            A prefix coverage paths carry before repository-relative paths: the checkout's directory, for \
            absolute paths, or a Go module path. prefix=dir reads the paths under prefix as paths in the \
            repository directory dir, such as a Go module's own directory, and matches them there only. The value \
            splits at its last =, so a prefix that holds = takes a trailing =, as in /tmp/build=/project=; an \
            empty dir is the repository's root. A \\ in dir separates folders as / does, so dir cannot name a \
            folder whose name holds \\. Repeatable; each coverage path takes the longest prefix that leads it. A \
            prefix starting with /, . or ~ is made absolute.
            """,
            valueName: "prefix[=dir]"
        )
    )
    var coverageRoot: [String] = []

    func validate() throws {
        if coverage.isEmpty, coverageFormat != nil || !coverageRoot.isEmpty {
            throw ValidationError("--coverage-format and --coverage-root apply to --coverage files, so give one.")
        }
        for value in coverageRoot {
            _ = try Self.root(value)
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
        let options = try FlowCoverageOptions(roots: roots(context: context), noise: noise)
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

    /// Each `--coverage-root`, its prefix made absolute when it is a file path rather than a Go module path.
    private func roots(context: CommandContext) throws -> [CoverageRoot] {
        try coverageRoot.map { value in
            let root = try Self.root(value)
            guard root.prefix.hasPrefix("/") || root.prefix.hasPrefix(".") || root.prefix.hasPrefix("~") else {
                return root
            }
            return CoverageRoot(
                prefix: context.fileURL(root.prefix, isDirectory: true).path,
                directory: root.directory,
                exclusive: root.isExclusive
            )
        }
    }

    /// A `--coverage-root` value as a root: `PREFIX`, or `PREFIX=DIR` split at the last `=`, so a prefix that holds
    /// `=` needs a trailing `=` for an empty DIR, the repository's root. DIR must be relative and stay in the
    /// repository, so it cannot start with `/`, `\` or `~`; it is given without `.` components or a trailing `/`,
    /// and each `..` removes the component before it. As a shorthand for directories written on Windows, a `\` in
    /// DIR separates folders as `/` does, so DIR cannot name a folder whose name holds `\`, though
    /// `CoverageRoot.directory`, which `/` alone separates, can. A value with `=` maps its prefix explicitly, so its
    /// root is exclusive, and the paths under the prefix match in DIR only, even when DIR is empty or `.`.
    static func root(_ value: String) throws -> CoverageRoot {
        guard let separator = value.lastIndex(of: "=") else { return CoverageRoot(prefix: value) }
        let prefix = String(value[..<separator])
        let directory = value[value.index(after: separator)...]
        guard !prefix.isEmpty else {
            throw ValidationError(
                "--coverage-root \(value) gives no prefix before =, such as the checkout's directory or a Go "
                    + "module path."
            )
        }
        guard !directory.hasPrefix("/"), !directory.hasPrefix("\\"), !directory.hasPrefix("~") else {
            throw ValidationError(
                "--coverage-root \(value) gives the directory \(directory), which must be relative to the "
                    + "repository's root."
            )
        }
        var components: [Substring] = []
        for component in directory.split(whereSeparator: { $0 == "/" || $0 == "\\" }) where component != "." {
            guard component == ".." else {
                components.append(component)
                continue
            }
            guard components.popLast() != nil else {
                throw ValidationError(
                    "--coverage-root \(value) gives the directory \(directory), which leaves the repository."
                )
            }
        }
        return CoverageRoot(prefix: prefix, directory: components.joined(separator: "/"), exclusive: true)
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
