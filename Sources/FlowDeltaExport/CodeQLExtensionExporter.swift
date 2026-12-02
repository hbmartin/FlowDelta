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
///   `ext/default-alert-filter.json` (`"data": []`) relies on. So a revision without changed paths is written as
///   the row `["", 0, 0]`, which matches no file, as the CodeQL Action's `diffRangeExtensionPackContents` does in
///   `github/codeql-action` at commit `59eef11` (`src/analyze.ts`), which also writes forward slashes,
///   double-quoted paths and `checkPresence: false`. A changed path whose lines FlowDelta cannot name is written
///   whole, as `[path, 0, 0]` (see ``AffectedRanges``).
///
/// The Action joins each path to the checkout path the database was created from, so pass that directory as
/// `sourceRoot`: the `--source-root` of `codeql database create`, or the working directory it ran in.
///
/// The Action loads the file from an extension pack (see ``packManifest(name:extensionFile:)``) with
/// `codeql database analyze --additional-packs <pack directory> --extension-packs <pack name>`.
public struct CodeQLExtensionExporter: Hashable, Sendable {
    /// The pack that declares the predicate.
    public static let pack = "codeql/util"
    /// The extensible predicate the rows are for.
    public static let extensible = "restrictAlertsTo"

    /// The absolute directory the ranges' relative paths are joined to, normalized: forward slashes, no `.` or
    /// `..` segments or repeated slashes, and no trailing slash unless it is a filesystem root such as `/` or `C:/`.
    public let sourceRoot: String

    /// An exporter that joins relative paths to `sourceRoot`, the absolute path of the directory CodeQL's database
    /// was created from. CodeQL matches absolute paths only, so a relative root would make every row match no file
    /// and suppress every alert. A POSIX path (`/work/repo`), a Windows drive path (`C:\work\repo` or
    /// `C:/work/repo`) and a UNC path (`\\server\share`) are absolute; anything else, the empty string
    /// included, throws ``CodeQLExtensionError/sourceRootNotAbsolute(_:)``.
    public init(sourceRoot: String) throws {
        self.sourceRoot = try Self.normalizedRoot(sourceRoot)
    }

    /// The data extension YAML for `ranges`: one `[path, first, last]` row per range, in file and line order, with
    /// relative paths joined to ``sourceRoot`` and absolute ones written as they are.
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

    /// The data extension YAML for the `scope` lines of `report` once `noise` hides what it hides, with each of
    /// `additionalChangedPaths` the report does not list written whole (see
    /// ``AffectedRanges/init(report:scope:noise:additionalChangedPaths:)``).
    public func render(
        _ report: RevisionFlowDeltaReport,
        scope: AffectedRangeScope = .impact,
        noise: FlowNoisePolicy = .showAll,
        additionalChangedPaths: [String] = []
    ) -> String {
        render(AffectedRanges(
            report: report,
            scope: scope,
            noise: noise,
            additionalChangedPaths: additionalChangedPaths
        ))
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
        guard Self.rootPrefix(of: path.replacingBackslashes()) == nil else { return path }
        return sourceRoot.hasSuffix("/") ? sourceRoot + path : sourceRoot + "/" + path
    }

    /// `root` with forward slashes, without `.` and `..` segments or repeated slashes, and without a trailing slash
    /// unless it is a filesystem root.
    private static func normalizedRoot(_ root: String) throws -> String {
        let slashed = root.replacingBackslashes()
        guard let prefix = rootPrefix(of: slashed) else { throw CodeQLExtensionError.sourceRootNotAbsolute(root) }
        var segments: [Substring] = []
        for segment in slashed.dropFirst(prefix.count).split(separator: "/") {
            switch segment {
            case ".":
                continue
            case "..":
                _ = segments.popLast()
            default:
                segments.append(segment)
            }
        }
        return prefix + segments.joined(separator: "/")
    }

    /// The filesystem root an absolute path with forward slashes starts with: `//` for a UNC path such as
    /// `//server/share`, `/` for another POSIX path, or the drive, such as `C:/`, for a Windows path. Nil for a
    /// relative path.
    private static func rootPrefix(of path: String) -> String? {
        if path.hasPrefix("//"), let third = path.dropFirst(2).first, third != "/" {
            return "//"
        }
        if path.hasPrefix("/") {
            return "/"
        }
        let characters = Array(path.prefix(3))
        guard characters.count == 3, characters[0].isASCII, characters[0].isLetter, characters[1] == ":",
              characters[2] == "/"
        else { return nil }
        return String(characters)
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

/// Why a ``CodeQLExtensionExporter`` cannot be made.
public enum CodeQLExtensionError: Error, Equatable, Sendable {
    /// The source root, as given, is empty or not an absolute path.
    case sourceRootNotAbsolute(String)
}

private extension String {
    func replacingBackslashes() -> String {
        String(map { $0 == "\\" ? "/" : $0 })
    }
}
