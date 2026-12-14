import Foundation

/// The target evidence carried by a Cargo manifest already read for a Rust comparison.
struct RustCargoManifest {
    private static let targetSections = ["[lib]", "[[bin]]", "[[example]]", "[[test]]", "[[bench]]"]

    private var package: [String: String] = [:]
    private var library: [String: String] = [:]
    private var targetPaths: Set<String> = []
    private var hasManualTarget = false

    init(_ text: String) {
        var section = ""
        for line in text.split(whereSeparator: \.isNewline) {
            let content = Self.content(of: line)
            if content.hasPrefix("[") {
                section = content
                hasManualTarget = hasManualTarget || Self.targetSections.contains(section)
                continue
            }
            let pair = content.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2 else { continue }
            let key = pair[0]
            let value = pair[1]
            if section == "[package]" {
                package[key] = value
            } else if section == "[lib]" {
                library[key] = value
            }
            if Self.targetSections.contains(section), key == "path", let path = Self.string(value) {
                targetPaths.insert(path)
            }
        }
    }

    var libraryName: String? {
        guard let name = Self.string(library["name"] ?? package["name"]),
              name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        else { return nil }
        return name.replacingOccurrences(of: "-", with: "_")
    }

    func targets(in sourceDirectory: String, files: Set<String>) -> Set<String> {
        let prefix = String(sourceDirectory.dropLast(3))
        let explicit = targetPaths.compactMap { Self.relativePath($0).map { prefix + $0 } }
        guard package["name"] != nil else { return Set(explicit) }
        let defaults = !hasManualTarget || (Self.string(package["edition"]).flatMap(Int.init) ?? 2015) >= 2018
        let discovered = files.filter { file in
            guard file.hasPrefix(prefix) else { return false }
            let relative = file.dropFirst(prefix.count)
            let option = Self.discoveryOption(for: relative)
            return option.map { package[$0].map { $0 == "true" } ?? defaults } ?? false
        }
        return discovered.union(explicit)
    }

    private static func discoveryOption(for path: Substring) -> String? {
        switch path {
        case "src/lib.rs": return "autolib"
        case "src/main.rs": return "autobins"
        default: break
        }
        let prefixes = [
            ("src/bin/", "autobins"),
            ("tests/", "autotests"),
            ("benches/", "autobenches"),
            ("examples/", "autoexamples")
        ]
        guard let (prefix, option) = prefixes.first(where: { path.hasPrefix($0.0) }) else { return nil }
        let tail = path.dropFirst(prefix.count).split(separator: "/")
        let conventional = (tail.count == 1 && tail[0].hasSuffix(".rs")) || (tail.count == 2 && tail[1] == "main.rs")
        return conventional ? option : nil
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
