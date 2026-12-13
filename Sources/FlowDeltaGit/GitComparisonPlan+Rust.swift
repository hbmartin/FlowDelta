import FlowDeltaCore
import Foundation

extension GitComparisonPlan {
    /// Conventional Cargo ownership evidence, kept per package and read from the comparison side it describes.
    func supplementalRustContext(
        in snapshots: [SourceSnapshot], source: Source, runner: GitCommandRunner, limit: Int
    ) async throws -> [String: RustModules.RevisionContext] {
        let rust = snapshots.filter { $0.language == .rust }
        let changed = Set(rust.map(\.path))
        var candidates: [String: Set<String>] = [:]
        for snapshot in rust {
            for directory in RustModules.packageSources(ofFile: snapshot.path) {
                let package = String(directory.dropLast(3))
                candidates[directory, default: []].formUnion([
                    directory + "/lib.rs", directory + "/main.rs", package + "Cargo.toml"
                ])
                let prefix = directory + "/"
                guard snapshot.path.hasPrefix(prefix) else { continue }
                var stem = directory
                for component in snapshot.path.dropFirst(prefix.count).split(separator: "/").dropLast() {
                    stem += "/" + component
                    candidates[directory, default: []].formUnion([stem + ".rs", stem + "/mod.rs"])
                }
            }
        }

        // Bound optional work independently of the number of files in the comparison.
        let paths = Set(candidates.values.joined()).subtracting(changed).sorted()
        let texts = try await optionalSourceTexts(
            Array(paths.prefix(192)), source: source, runner: runner, limit: min(limit, 65536), fallbackLanguage: .rust
        )
        let available = Dictionary(uniqueKeysWithValues: texts)
        var result: [String: RustModules.RevisionContext] = [:]
        for (directory, paths) in candidates {
            try Task.checkCancellation()
            var context = RustModules.RevisionContext()
            for path in paths.sorted() {
                guard let text = available[path] else { continue }
                if path.hasSuffix("Cargo.toml") {
                    context.libraryNames[directory] = Self.rustLibraryName(in: text)
                } else {
                    context.modules[path] = RustModules.moduleDeclarations(in: text)
                }
            }
            if !context.modules.isEmpty || !context.libraryNames.isEmpty {
                result[directory] = context
            }
        }
        return result
    }

    static func attachRustContext(_ contexts: [String: RustModules.RevisionContext], to snapshot: SourceSnapshot)
        -> SourceSnapshot
    {
        guard snapshot.language == .rust else { return snapshot }
        var combined = RustModules.RevisionContext()
        for directory in RustModules.packageSources(ofFile: snapshot.path).sorted() {
            guard let context = contexts[directory] else { continue }
            combined.modules.merge(context.modules) { first, _ in first }
            combined.libraryNames.merge(context.libraryNames) { first, _ in first }
        }
        return combined.modules.isEmpty && combined.libraryNames.isEmpty
            ? snapshot : snapshot.with(rustRevisionContext: combined)
    }

    private static func rustLibraryName(in manifest: String) -> String? {
        var section: String?
        var package: String?
        var library: String?
        for line in manifest.split(whereSeparator: \.isNewline) {
            let text = (line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
                .trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("[") {
                section = text
                continue
            }
            guard section == "[package]" || section == "[lib]" else { continue }
            let parts = text.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, parts[0] == "name", let quote = parts[1].first,
                  quote == "\"" || quote == "'", parts[1].last == quote, parts[1].count > 2
            else { continue }
            let name = parts[1].dropFirst().dropLast()
            guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { continue }
            let normalized = name.replacingOccurrences(of: "-", with: "_")
            if section == "[lib]" {
                library = normalized
            } else {
                package = normalized
            }
        }
        return library ?? package
    }
}
