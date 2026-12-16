import Foundation

/// The target evidence carried by a Cargo manifest already read for a Rust comparison.
struct RustCargoManifest {
    private enum TargetKind: String {
        case library = "[lib]"
        case binary = "[[bin]]"
        case example = "[[example]]"
        case test = "[[test]]"
        case benchmark = "[[bench]]"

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

    private var package: [String: String] = [:]
    private var manualTargets: [Target] = []
    private(set) var isWorkspace = false
    private(set) var workspaceEdition: Int?
    var inheritedEdition: Int?

    init(_ text: String) {
        var inPackage = false
        var inWorkspace = false
        var inWorkspacePackage = false
        var target: Int?
        for line in text.split(whereSeparator: \.isNewline) {
            let content = Self.content(of: line)
            if content.hasPrefix("[") {
                inPackage = content == "[package]"
                inWorkspace = content == "[workspace]"
                inWorkspacePackage = content == "[workspace.package]"
                isWorkspace = isWorkspace || inWorkspace || inWorkspacePackage
                target = nil
                if let kind = TargetKind(rawValue: content) {
                    target = manualTargets.count
                    manualTargets.append(Target(kind: kind))
                }
                continue
            }
            let pair = content.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2 else { continue }
            let key = pair[0].split(separator: ".").map { $0.trimmingCharacters(in: .whitespaces) }
                .joined(separator: ".")
            if inPackage {
                package[key] = pair[1]
            } else if (inWorkspacePackage && key == "edition") || (inWorkspace && key == "package.edition") {
                workspaceEdition = Self.string(pair[1]).flatMap(Int.init)
            } else if let target {
                switch pair[0] {
                case "name": manualTargets[target].name = Self.string(pair[1])
                case "path": manualTargets[target].path = Self.string(pair[1])
                default: break
                }
            }
        }
    }

    /// Whether the manifest describes a package, and not only a workspace.
    var isPackage: Bool {
        package["name"] != nil
    }

    private var library: Target? {
        manualTargets.first { $0.kind == .library }
    }

    var libraryName: String? {
        guard let name = library?.name ?? Self.string(package["name"]),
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
        if let explicit = package[kind.discoveryKey] {
            return explicit == "true"
        }
        return kind == .library || modern || !manualTargets.contains { $0.kind == kind }
    }

    var inheritsEdition: Bool {
        package["edition.workspace"] == "true"
            || package["edition"]?.filter { !$0.isWhitespace } == "{workspace=true}"
    }

    var explicitWorkspace: String? {
        Self.string(package["workspace"])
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
        return Self.string(package["edition"]).flatMap(Int.init) ?? 2015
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
        if target.kind == .binary, name == Self.string(package["name"]) {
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
