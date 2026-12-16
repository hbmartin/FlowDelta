import Foundation

/// The target evidence carried by a Cargo manifest already read for a Rust comparison.
struct RustCargoManifest {
    private enum TargetKind: String {
        case library = "lib"
        case binary = "bin"
        case example
        case test
        case benchmark = "bench"

        /// The kind of target that a table header declares: `[lib]`, or an array of tables such as `[[bin]]`.
        init?(header: [String], isArray: Bool) {
            guard header.count == 1, let kind = Self(rawValue: header[0]), isArray == (kind != .library)
            else { return nil }
            self = kind
        }

        var directory: String {
            switch self {
            case .library: "src"
            case .binary: "src/bin"
            case .example: "examples"
            case .test: "tests"
            case .benchmark: "benches"
            }
        }

        /// The `[package]` key that turns discovery of this kind of target on or off.
        var discoveryKey: String {
            switch self {
            case .library: "autolib"
            case .binary: "autobins"
            case .example: "autoexamples"
            case .test: "autotests"
            case .benchmark: "autobenches"
            }
        }
    }

    private struct Target {
        let kind: TargetKind
        var name: String?
        var path: String?
    }

    /// The `[package]` table's values, each by its key parts after `package`, kept apart so that a quoted key that
    /// holds a dot, such as `"edition.workspace"`, is one key, as Cargo reads it, and not the dotted key
    /// `edition.workspace`.
    private var package: [[String]: String] = [:]
    private var manualTargets: [Target] = []
    private(set) var isWorkspace = false
    private(set) var workspaceEdition: Int?
    var inheritedEdition: Int?

    /// Reads each key by its full path of TOML key parts, the table header's followed by the dotted key's, so that a
    /// bare, basic-string or literal-string spelling of a key names the same key, as Cargo reads it.
    init(_ text: String) {
        var table: [String] = []
        var target: Int?
        for line in text.split(whereSeparator: \.isNewline) {
            let content = Self.content(of: line)
            if content.hasPrefix("[") {
                let isArray = content.hasPrefix("[[") && content.hasSuffix("]]")
                let brackets = isArray ? 2 : 1
                table = content.hasSuffix("]")
                    ? Self.keyParts(content.dropFirst(brackets).dropLast(brackets)) ?? [] : []
                isWorkspace = isWorkspace || table.first == "workspace"
                target = nil
                if let kind = TargetKind(header: table, isArray: isArray) {
                    target = manualTargets.count
                    manualTargets.append(Target(kind: kind))
                }
                continue
            }
            guard let (written, value) = Self.keyValue(content), let key = Self.keyParts(written) else { continue }
            let path = table + key
            if path.count > 1, path[0] == "package" {
                package[Array(path.dropFirst())] = value
            } else if path == ["workspace", "package", "edition"] {
                workspaceEdition = Self.string(value).flatMap(Int.init)
            } else if let target, key.count == 1 {
                switch key[0] {
                case "name": manualTargets[target].name = Self.string(value)
                case "path": manualTargets[target].path = Self.string(value)
                default: break
                }
            }
            isWorkspace = isWorkspace || path.first == "workspace"
        }
    }

    /// Whether the manifest describes a package, and not only a workspace.
    var isPackage: Bool {
        package[["name"]] != nil
    }

    private var library: Target? {
        manualTargets.first { $0.kind == .library }
    }

    var libraryName: String? {
        guard let name = library?.name ?? Self.string(package[["name"]]),
              name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        else { return nil }
        return name.replacingOccurrences(of: "-", with: "_")
    }

    func libraryRoot(in sourceDirectory: String, files: Set<String>) -> String? {
        let prefix = String(sourceDirectory.dropLast(3))
        if let library {
            return targetCandidates(library).first.map { prefix + $0 }
        }
        let conventional = prefix + "src/lib.rs"
        return files.contains(conventional) && targets(in: sourceDirectory, files: files).contains(conventional)
            ? conventional : nil
    }

    /// Only these manifest-directed paths need probing beyond the comparison's usual module and root guesses.
    func configuredTargetCandidates(in sourceDirectory: String) -> Set<String> {
        let prefix = String(sourceDirectory.dropLast(3))
        return Set(manualTargets.flatMap(targetCandidates).map { prefix + $0 })
    }

    func configuredTargets(
        in sourceDirectory: String, files: Set<String>, verified: Set<String>? = nil
    ) -> Set<String> {
        let prefix = String(sourceDirectory.dropLast(3))
        return Set(manualTargets.compactMap { target -> String? in
            let paths = targetCandidates(target).map { prefix + $0 }
            if target.path != nil || target.kind == .library {
                return paths.first
            }
            if let verified, !paths.allSatisfy(verified.contains) {
                return nil
            }
            let existing = paths.filter(files.contains)
            return existing.count == 1 ? existing.first : nil
        })
    }

    func targets(in sourceDirectory: String, files: Set<String>) -> Set<String> {
        let prefix = String(sourceDirectory.dropLast(3))
        let configured = configuredTargets(in: sourceDirectory, files: files)
        guard isPackage else { return configured }
        let modern = isEdition2018OrLater
        let discovered = files.filter { file in
            guard file.hasPrefix(prefix) else { return false }
            let relative = file.dropFirst(prefix.count)
            guard relative != "src/lib.rs" || library == nil else { return false }
            return Self.discoveryKind(for: relative).map { discovers($0, modern: modern) } ?? false
        }
        return discovered.union(configured)
    }

    /// Cargo discovers a kind of target when its `auto*` key says so. Without the key it always discovers the
    /// library, and discovers another kind from the 2018 edition on, or in 2015 while no target of the kind is
    /// declared.
    private func discovers(_ kind: TargetKind, modern: Bool) -> Bool {
        if let explicit = package[[kind.discoveryKey]] {
            return explicit == "true"
        }
        return kind == .library || modern || !manualTargets.contains { $0.kind == kind }
    }

    var inheritsEdition: Bool {
        if package[["edition", "workspace"]] == "true" {
            return true
        }
        guard let edition = package[["edition"]]?.trimmingCharacters(in: .whitespaces),
              edition.hasPrefix("{"), edition.hasSuffix("}"),
              let (key, value) = Self.keyValue(String(edition.dropFirst().dropLast()))
        else { return false }
        return Self.keyParts(key) == ["workspace"] && value == "true"
    }

    var explicitWorkspace: String? {
        Self.string(package[["workspace"]])
    }

    /// An inherited edition whose workspace manifest was not read is taken to be 2018 or later, as workspace
    /// inheritance came long after the 2018 edition. Only a workspace manifest that was read can say 2015.
    private var isEdition2018OrLater: Bool {
        (edition ?? 2021) >= 2018
    }

    /// The package's edition: its own, the workspace's that it inherits, or Cargo's default of 2015 when it names
    /// none. Nil for a manifest that is not a package's, and for an inherited edition whose workspace manifest was
    /// not read.
    var edition: Int? {
        guard isPackage else { return nil }
        if inheritsEdition {
            return inheritedEdition
        }
        return Self.string(package[["edition"]]).flatMap(Int.init) ?? 2015
    }

    private func targetCandidates(_ target: Target) -> [String] {
        if let path = target.path {
            return Self.relativePath(path).map { [$0] } ?? []
        }
        if target.kind == .library {
            return ["src/lib.rs"]
        }
        guard let name = target.name, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        else { return [] }
        let stem = target.kind.directory + "/" + name
        var paths = [stem + ".rs", stem + "/main.rs"]
        if target.kind == .binary, name == Self.string(package[["name"]]) {
            paths.append("src/main.rs")
        }
        return paths
    }

    private static func discoveryKind(for path: Substring) -> TargetKind? {
        switch path {
        case "src/lib.rs": return .library
        case "src/main.rs": return .binary
        default: break
        }
        let kinds: [TargetKind] = [.binary, .test, .benchmark, .example]
        guard let kind = kinds.first(where: { path.hasPrefix($0.directory + "/") }) else { return nil }
        let tail = path.dropFirst(kind.directory.count + 1).split(separator: "/")
        let conventional = (tail.count == 1 && tail[0].hasSuffix(".rs")) || (tail.count == 2 && tail[1] == "main.rs")
        return conventional ? kind : nil
    }

    private static func relativePath(_ path: String) -> String? {
        guard !path.hasPrefix("/"), path.hasSuffix(".rs") else { return nil }
        var components: [Substring] = []
        for component in path.split(separator: "/") where component != "." {
            if component == ".." {
                guard !components.isEmpty else { return nil }
                components.removeLast()
            } else {
                components.append(component)
            }
        }
        return components.joined(separator: "/")
    }

    /// A key and its value: the text on each side of the first `=` outside a quoted key part, trimmed.
    private static func keyValue(_ content: String) -> (key: Substring, value: String)? {
        var quote: Character?
        for index in content.indices {
            let character = content[index]
            if let open = quote {
                if character == open {
                    quote = nil
                }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "=" {
                let value = content[content.index(after: index)...].trimmingCharacters(in: .whitespaces)
                return (content[..<index], value)
            }
        }
        return nil
    }

    /// The parts of a dotted TOML key or table header, without the whitespace around its dots or the quotes of a
    /// basic or literal string part. Nil when a part is empty or malformed, or a quote is not closed. A basic string
    /// part keeps any escape as written, so it names no key that Cargo reads.
    private static func keyParts(_ key: Substring) -> [String]? {
        var parts: [String] = []
        var part = ""
        var quote: Character?
        // Whether the part has begun, and whether it has ended so that only whitespace or a dot may follow it.
        var started = false
        var ended = false
        for character in key {
            if let open = quote {
                if character == open {
                    quote = nil
                    ended = true
                } else {
                    part.append(character)
                }
            } else if character == "." {
                guard started else { return nil }
                parts.append(part)
                part = ""
                started = false
                ended = false
            } else if character.isWhitespace {
                ended = started
            } else {
                guard !ended else { return nil }
                if character == "\"" || character == "'" {
                    guard !started else { return nil }
                    quote = character
                } else {
                    part.append(character)
                }
                started = true
            }
        }
        guard quote == nil, started else { return nil }
        return parts + [part]
    }

    private static func string(_ value: String?) -> String? {
        guard let value, let first = value.first, first == "\"" || first == "'",
              value.last == first, value.count > 2
        else { return nil }
        return String(value.dropFirst().dropLast())
    }

    private static func content(of line: Substring) -> String {
        var quote: Character?
        var escaped = false
        for index in line.indices {
            let character = line[index]
            if escaped {
                escaped = false
            } else if quote == "\"", character == "\\" {
                escaped = true
            } else if let open = quote {
                if character == open {
                    quote = nil
                }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "#" {
                return line[..<index].trimmingCharacters(in: .whitespaces)
            }
        }
        return line.trimmingCharacters(in: .whitespaces)
    }
}
