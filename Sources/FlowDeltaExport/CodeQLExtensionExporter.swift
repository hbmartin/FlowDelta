import FlowDeltaCore

/// Writes ``AffectedRanges`` as a CodeQL data extension for the `restrictAlertsTo` extensible predicate, so CodeQL's
/// diff-informed queries may skip alerts outside the lines a revision changed or affected.
///
/// The predicate's contract, as read from `github/codeql` at commit `0bcd916` (2026-12-02; the file last changed in
/// `82e4fc9`), `shared/util/codeql/util/AlertFiltering.qll`, and the `codeql/util` pack of `shared/util/qlpack.yml`:
///
/// - It is `extensible predicate restrictAlertsTo(string filePath, int lineStart, int lineEnd)` in `codeql/util`.
/// - `filePath` is absolute. `lineStart` and `lineEnd` are 1-based and inclusive, and `0, 0` matches the whole file.
/// - It is active only when it has rows: with none, queries report every alert, as the pack's own
///   `ext/default-alert-filter.json` (`"data": []`) relies on. So a revision without ranges is written as the row
///   `["", 0, 0]`, which matches no file, as the CodeQL Action's `diffRangeExtensionPackContents` does in
///   `github/codeql-action` at commit `59eef11` (`src/analyze.ts`), which also writes forward slashes,
///   double-quoted paths and `checkPresence: false`.
///
/// The Action loads the file from an extension pack (see ``packManifest(name:extensionFile:)``) with
/// `codeql database analyze --additional-packs <pack directory> --extension-packs <pack name>`.
public struct CodeQLExtensionExporter: Hashable, Sendable {
    /// The pack that declares the predicate.
    public static let pack = "codeql/util"
    /// The extensible predicate the rows are for.
    public static let extensible = "restrictAlertsTo"

    /// The directory the ranges' paths are relative to, such as the checkout's absolute path, or nil to write the
    /// paths as the ranges name them. CodeQL matches absolute paths only. Backslashes in the root are written as
    /// forward slashes, and a path that is already absolute is written as it is.
    public var sourceRoot: String?

    public init(sourceRoot: String? = nil) {
        self.sourceRoot = sourceRoot
    }

    /// The data extension YAML for `ranges`: one `[path, first, last]` row per range, in file and line order.
    public func render(_ ranges: AffectedRanges) -> String {
        var rows = ranges.files.flatMap { file in
            let path = Self.yamlQuoted(absolutePath(file.path))
            return file.ranges.map { "      - [\(path), \($0.first), \($0.last)]" }
        }
        if rows.isEmpty {
            rows = ["      - [\"\", 0, 0]"]
        }
        let lines = [
            "# FlowDelta \(ranges.scope.rawValue) ranges for CodeQL diff-informed queries.",
            "extensions:",
            "  - addsTo:",
            "      pack: \(Self.pack)",
            "      extensible: \(Self.extensible)",
            "      checkPresence: false",
            "    data:"
        ] + rows
        return lines.joined(separator: "\n") + "\n"
    }

    /// The data extension YAML for the `scope` lines of `report` once `noise` hides what it hides.
    public func render(
        _ report: RevisionFlowDeltaReport,
        scope: AffectedRangeScope = .impact,
        noise: FlowNoisePolicy = .showAll
    ) -> String {
        render(AffectedRanges(report: report, scope: scope, noise: noise))
    }

    /// A `qlpack.yml` for a library pack named `name` that adds the data extension file `extensionFile`, a path
    /// relative to the pack directory, to `codeql/util`.
    public static func packManifest(name: String, extensionFile: String) -> String {
        """
        name: \(yamlQuoted(name))
        version: 0.0.0
        library: true
        extensionTargets:
          \(pack): "*"
        dataExtensions:
          - \(yamlQuoted(extensionFile))

        """
    }

    private func absolutePath(_ path: String) -> String {
        guard let sourceRoot, !path.hasPrefix("/") else { return path }
        var root = sourceRoot.replacingBackslashes()
        while root.hasSuffix("/") {
            root.removeLast()
        }
        return root + "/" + path
    }

    /// `text` as a YAML double-quoted scalar. Quotes, backslashes and characters YAML does not print, or reads as
    /// line breaks or a byte order mark, are escaped.
    static func yamlQuoted(_ text: String) -> String {
        var quoted = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": quoted += "\\\""
            case "\\": quoted += "\\\\"
            case "\t": quoted += "\\t"
            case "\n": quoted += "\\n"
            case "\r": quoted += "\\r"
            default:
                if isPrintableInYAML(scalar) {
                    quoted.unicodeScalars.append(scalar)
                } else {
                    let hex = String(scalar.value, radix: 16, uppercase: true)
                    quoted += "\\u" + String(repeating: "0", count: max(4 - hex.count, 0)) + hex
                }
            }
        }
        return quoted + "\""
    }

    /// YAML 1.2's printable set, less U+0085, U+2028 and U+2029, which YAML 1.1 reads as line breaks, and U+FEFF.
    private static func isPrintableInYAML(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x20 ... 0x7E, 0xA0 ... 0x2027, 0x202A ... 0xD7FF, 0xE000 ... 0xFEFE, 0xFF00 ... 0xFFFD,
             0x10000 ... 0x10FFFF:
            true
        default:
            false
        }
    }
}

private extension String {
    func replacingBackslashes() -> String {
        String(map { $0 == "\\" ? "/" : $0 })
    }
}
