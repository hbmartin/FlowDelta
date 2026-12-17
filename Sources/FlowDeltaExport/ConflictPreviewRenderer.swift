import FlowDeltaCore
import Foundation

/// Renders a conflict preview as plain text, Markdown or JSON.
///
/// Text and Markdown start with the base and both branches, then list the findings by file and, within a file, by
/// function. Files and functions appear in the order of their first finding, so the most severe come first, and
/// findings outside any function come last in their file, under "outside functions". Each finding shows its kind,
/// confidence, prompt and both branches' locations with 1-based lines. When either branch's analysis failed, a
/// Diagnostics section lists those errors last, each naming its branch, and the summary names each file that could
/// not be analyzed, whose overlap is unknown, instead of claiming no findings. Both formats escape control
/// characters from the analyzed code, and Markdown writes code as code spans.
public struct ConflictPreviewRenderer: Sendable {
    /// The most terminal columns of a label a location shows; longer labels end in "…".
    static let labelLimit = 60

    public init() {}

    /// Plain text, ending in a newline.
    public func text(_ preview: FlowConflictPreview) -> String {
        let header = "Merge review prompts: base \(escaped(preview.base.value)), left \(escaped(preview.left.value)), "
            + "right \(escaped(preview.right.value))"
        var blocks = [[header, summary(preview, quote: escaped)]]
        for file in groups(preview) {
            var lines = [escaped(file.path)]
            for function in file.functions {
                lines.append("  " + (function.name.map(escaped) ?? "(outside functions)"))
                for finding in function.findings {
                    let kind = "[\(finding.kind.displayName), \(finding.confidence.rawValue)]"
                    lines.append("    \(kind) \(escaped(finding.prompt))")
                    lines.append("      left:  \(textLocation(finding.left))")
                    lines.append("      right: \(textLocation(finding.right))")
                }
            }
            blocks.append(lines)
        }
        if let diagnostics = preview.diagnostics, !diagnostics.isEmpty {
            blocks.append(["Diagnostics:"] + diagnostics.map { "  " + escaped($0.message) })
        }
        return blocks.map { $0.joined(separator: "\n") }.joined(separator: "\n\n") + "\n"
    }

    /// A Markdown section headed `## Merge review prompts`, ending in a newline.
    public func markdown(_ preview: FlowConflictPreview) -> String {
        let revisions = "Base \(code(preview.base.value)), left \(code(preview.left.value)), right "
            + "\(code(preview.right.value))."
        var lines = ["## Merge review prompts", "", "\(revisions) \(summary(preview, quote: code))"]
        for file in groups(preview) {
            lines += ["", "### \(code(file.path))"]
            for function in file.functions {
                lines += ["", "#### " + (function.name.map(code) ?? "Outside functions"), ""]
                for finding in function.findings {
                    let kind = finding.kind.displayName.prefix(1).uppercased() + finding.kind.displayName.dropFirst()
                    lines.append("- **\(kind)** (\(finding.confidence.rawValue) confidence): \(finding.prompt)")
                    lines.append("  - Left: \(markdownLocation(finding.left))")
                    lines.append("  - Right: \(markdownLocation(finding.right))")
                }
            }
        }
        if let diagnostics = preview.diagnostics, !diagnostics.isEmpty {
            lines += ["", "### Diagnostics", ""] + diagnostics.map { "- " + Self.markdownEscaped($0.message) }
        }
        return lines.map(TextTable.escapingControlCharacters).joined(separator: "\n") + "\n"
    }

    /// Pretty-printed JSON with sorted keys, ending in a newline.
    public func json(_ preview: FlowConflictPreview) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let rendered = try String(data: encoder.encode(preview), encoding: .utf8) else {
            throw FlowDeltaExportError.stringEncoding
        }
        return rendered + "\n"
    }

    // MARK: Parts

    private struct FunctionGroup {
        let name: String?
        var findings: [FlowConflictFinding]
    }

    private struct FileGroup {
        let path: String
        var functions: [FunctionGroup]
    }

    /// The findings by file, then function, each in the order of its first finding, with findings outside any
    /// function last in their file. A file is its path's bytes, so the files at two spellings of a path, with an
    /// accent composed two ways, get a group each.
    private func groups(_ preview: FlowConflictPreview) -> [FileGroup] {
        var files: [FileGroup] = []
        var fileIndex: [ExactPath: Int] = [:]
        for finding in preview.findings {
            let index = fileIndex[ExactPath(finding.path)] ?? files.count
            if index == files.count {
                fileIndex[ExactPath(finding.path)] = index
                files.append(FileGroup(path: finding.path, functions: []))
            }
            if let function = files[index].functions.firstIndex(where: { $0.name == finding.functionName }) {
                files[index].functions[function].findings.append(finding)
            } else {
                files[index].functions.append(FunctionGroup(name: finding.functionName, findings: [finding]))
            }
        }
        return files.map { file in
            var file = file
            file.functions = file.functions.filter { $0.name != nil } + file.functions.filter { $0.name == nil }
            return file
        }
    }

    /// How many findings there are, and the files whose overlap is unknown because their analysis failed, each
    /// path written by `quote`, once for its bytes.
    private func summary(_ preview: FlowConflictPreview, quote: (String) -> String) -> String {
        let failed = (preview.diagnostics ?? []).filter(\.failsItsFile).compactMap { $0.path.map(ExactPath.init) }
        let unanalyzed = Set(failed).sorted().map(\.path)
        let unknown = unanalyzed.isEmpty ? "" : " Could not analyze \(unanalyzed.map(quote).joined(separator: ", ")), "
            + "so whether both branches change the same code there is unknown."
        guard !preview.findings.isEmpty || preview.omittedCount > 0 else {
            guard unanalyzed.isEmpty else {
                return "No findings in the analyzed files." + unknown
            }
            return "No findings: the analysis sees no statement, data, decision, call, declaration or line that both "
                + "branches change."
        }
        let count = preview.findings.count
        let omitted = preview.omittedCount > 0 ? " (\(preview.omittedCount) more not shown)" : ""
        return "\(count) finding\(count == 1 ? "" : "s")\(omitted). They point at code to read together; they do "
            + "not predict the merge." + unknown
    }

    private func textLocation(_ location: FlowConflictLocation) -> String {
        "\(location.state.rawValue) at \(escaped(place(location)))  \(escaped(label(location.label)))"
    }

    private func markdownLocation(_ location: FlowConflictLocation) -> String {
        "\(location.state.rawValue) at \(code(place(location))): \(code(label(location.label)))"
    }

    /// The path, with the 1-based line the range starts on when there is one.
    private func place(_ location: FlowConflictLocation) -> String {
        location.range.map { "\(location.path):\($0.start.line + 1)" } ?? location.path
    }

    /// The label on one line, with runs of whitespace as one space, cut to `labelLimit` terminal columns.
    private func label(_ text: String) -> String {
        DisplayWidth.truncate(
            text.split(whereSeparator: \.isWhitespace).joined(separator: " "),
            toWidth: Self.labelLimit
        )
    }

    private func escaped(_ text: String) -> String {
        TextTable.escapingControlCharacters(text)
    }

    private func code(_ text: String) -> String {
        FlowWalkthrough.code(text)
    }

    private static let markdownPunctuation: Set<Character> = ["\\", "`", "*", "_", "[", "]", "<", ">", "~", "|", "&"]

    /// `text` on one line, with control characters and Markdown's inline punctuation escaped.
    private static func markdownEscaped(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        var result = ""
        for character in TextTable.escapingControlCharacters(line) {
            if markdownPunctuation.contains(character) {
                result.append("\\")
            }
            result.append(character)
        }
        return result
    }
}
