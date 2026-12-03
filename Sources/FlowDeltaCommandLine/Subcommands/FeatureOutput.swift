@preconcurrency import ArgumentParser
import FlowDeltaCore
import FlowDeltaExport
import Foundation

/// A format the feature subcommands write: their documents as plain text, Markdown, or JSON.
enum FeatureFormat: String, CaseIterable, ExpressibleByArgument {
    case text
    case markdown
    case json

    /// Help shows the spelling `--format` accepts rather than the Swift case name.
    var defaultValueDescription: String {
        rawValue
    }
}

/// Where and how a feature subcommand writes its document: `--format` and `-o`/`--output`.
///
/// `analyze`'s `OutputOptions` lists report formats, such as table and SARIF, that a feature document has no
/// rendering in, so the feature subcommands take these options instead.
struct FeatureOutputOptions: ParsableArguments {
    @Option(name: .long, help: "Output format: text, markdown, or json. (default: text)")
    var format: FeatureFormat?

    @Option(name: [.customShort("o"), .long], help: "Write output to this path instead of standard output.")
    var output: String?

    /// The format to write: `--format`, or text.
    var resolvedFormat: FeatureFormat {
        format ?? .text
    }

    /// A writer for `--output` or standard output, made before any analysis so an output path that cannot be
    /// written fails first.
    func writer(context: CommandContext) throws -> FeatureOutputWriter {
        let destination: OutputDestination = output.map { .file(path: $0) } ?? .standardOutput
        return try FeatureOutputWriter(
            writer: OutputWriter(context: context, destinations: [destination]),
            destination: destination
        )
    }
}

/// Writes one feature document to its destination.
struct FeatureOutputWriter {
    let writer: OutputWriter
    let destination: OutputDestination

    /// Writes `text` and returns whether standard output's reader left before reading all of it, which ends a run
    /// cleanly once its exit status is decided. A reader leaving a FIFO given as `--output` is a write error.
    func write(_ text: String) throws -> Bool {
        do {
            try writer.write([RenderedOutput(text: text, destination: destination)])
        } catch OutputWriterError.brokenPipe {
            guard case let .file(path) = destination else { return true }
            throw OutputWriterError.fileWriteFailed(path: path, reason: "Its reader closed it before reading all.")
        }
        return false
    }

    /// Writes `text`, ending the run cleanly when standard output's reader left early.
    func finish(_ text: String) throws {
        if try write(text) {
            throw OutputWriterError.brokenPipe
        }
    }
}

/// The `--noise` policy a feature subcommand shows changes under.
struct FeatureNoiseOptions: ParsableArguments {
    @Option(name: .long, help: "Noise to hide: show-all, hide-formatting, or hide-cosmetic. Rewrites are never hidden.")
    var noise: FlowNoisePolicy = .showAll
}

/// The error a lookup on the analyzed data fails with, such as a name that matches no function or several: its
/// message and the candidates to choose from, one per line. It exits with status 1, as other errors do, since the
/// command line was well formed.
struct FeatureLookupError: Error, CustomStringConvertible {
    let message: String
    var candidates: [String] = []

    var description: String {
        ([message] + candidates.map { "  " + $0 }).map(TextTable.escapingControlCharacters).joined(separator: "\n")
    }
}

/// Markdown punctuation escaping, for names and messages a feature subcommand writes outside a code span.
enum FeatureMarkdown {
    /// A fenced code block holding `text`, with a fence longer than any run of backticks in it.
    static func codeBlock(_ text: String, language: String = "text") -> String {
        var longest = 0
        var run = 0
        for character in text {
            run = character == "`" ? run + 1 : 0
            longest = max(longest, run)
        }
        let fence = String(repeating: "`", count: max(3, longest + 1))
        let body = text.hasSuffix("\n") ? text : text + "\n"
        return "\(fence)\(language)\n\(body)\(fence)\n"
    }
}
