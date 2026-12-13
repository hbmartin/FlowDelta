import FlowDeltaCore
import Foundation

extension GitComparisonPlan {
    /// How many unchanged paths a comparison side asks about, and how many of those that exist it reads.
    static let maximumRustContextPaths = 2048
    static let maximumRustContextTexts = 192

    /// Conventional Cargo ownership evidence, kept per package and read from the comparison side it describes.
    func supplementalRustContext(
        in snapshots: [SourceSnapshot], source: Source, runner: GitCommandRunner, limit: Int
    ) async throws -> [String: RustModules.RevisionContext] {
        let rust = snapshots.filter { $0.language == .rust }
        var candidates: [String: Set<String>] = [:]
        var guesses: [String: Set<String>] = [:]
        for snapshot in rust {
            for directory in RustModules.packageSources(ofFile: snapshot.path) {
                candidates[directory, default: []].formUnion(Self.rustPackagePaths(of: directory))
                let prefix = directory + "/"
                guard snapshot.path.hasPrefix(prefix) else { continue }
                var stem = directory
                for component in snapshot.path.dropFirst(prefix.count).split(separator: "/").dropLast() {
                    stem += "/" + component
                    guesses[directory, default: []].formUnion([stem + ".rs", stem + "/mod.rs"])
                }
            }
        }
        for (directory, paths) in guesses {
            candidates[directory, default: []].formUnion(paths)
        }

        // Bound optional work independently of the number of files in the comparison: by the paths asked about, most
        // of which do not exist, and by the texts read.
        let texts = try await optionalSourceTexts(
            Self.rustContextPaths(for: candidates.keys.sorted(), guesses: guesses, excluding: Set(rust.map(\.path))),
            source: source,
            runner: runner,
            limit: min(limit, 65536),
            fallbackLanguage: .rust,
            maximumTexts: Self.maximumRustContextTexts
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

    /// A package's manifest, then the crate roots in its source directory.
    private static func rustPackagePaths(of directory: String) -> [String] {
        [String(directory.dropLast(3)) + "Cargo.toml", directory + "/lib.rs", directory + "/main.rs"]
    }

    /// The unchanged paths to ask about, most useful first: every package's manifest, then every crate root, then
    /// the files that may declare a changed file's modules, one per package in turn and nearest the root first, so
    /// that no package goes without its name and root because others sort before it.
    static func rustContextPaths(
        for directories: [String], guesses: [String: Set<String>], excluding changed: Set<String>
    ) -> [String] {
        var seen = changed
        var paths: [String] = []
        func add(_ path: String) {
            if paths.count < maximumRustContextPaths, seen.insert(path).inserted {
                paths.append(path)
            }
        }
        let packages = directories.map(rustPackagePaths(of:))
        packages.compactMap(\.first).forEach(add)
        packages.flatMap { $0.dropFirst() }.forEach(add)
        let chains = directories.map { directory in
            guesses[directory, default: []].subtracting(changed)
                .map { (depth: $0.split(separator: "/").count, path: $0) }
                .sorted { $0 < $1 }.map(\.path)
        }
        var round = 0
        var remaining = true
        while remaining, paths.count < maximumRustContextPaths {
            remaining = false
            for chain in chains where round < chain.count {
                add(chain[round])
                remaining = true
            }
            round += 1
        }
        return paths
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
