import FlowDeltaCore
import Foundation

extension GitComparisonPlan {
    /// How many unchanged paths a comparison side asks about, and how many of those that exist it reads.
    static let maximumRustContextPaths = 2048
    static let maximumRustContextTexts = 192

    /// Cargo ownership evidence read from the comparison side it describes.
    func supplementalRustContext(
        in snapshots: [SourceSnapshot], source: Source, runner: GitCommandRunner, limit: Int
    ) async throws -> [String: RustModules.RevisionContext] {
        let changed = Set(snapshots.lazy.filter { $0.language == .rust }.map(\.path))
        guard !changed.isEmpty else { return [:] }

        let guesses = Self.rustModuleGuesses(for: changed)
        let directories = guesses.keys.sorted()
        let first = Self.rustContextPaths(for: directories, guesses: [:], excluding: changed)
        let ancestors = Self.rustAncestorManifests(
            of: changed, excluding: Set(first), maximum: Self.maximumRustContextPaths - first.count
        )
        let initial = first + ancestors
        let byteLimit = min(limit, 65536)
        var texts = try await Dictionary(uniqueKeysWithValues: optionalSourceTexts(
            initial,
            source: source,
            runner: runner,
            limit: byteLimit,
            fallbackLanguage: .rust,
            maximumTexts: Self.maximumRustContextTexts
        ))
        let conventional = Set(directories)
        var manifests: [String: RustCargoManifest] = [:]
        for path in initial where path.hasSuffix("Cargo.toml") {
            guard let text = texts[path] else { continue }
            let directory = String(path.dropLast("Cargo.toml".count)) + "src"
            let manifest = RustCargoManifest(text)
            if conventional.contains(directory) || !manifest.targets(in: directory, files: changed)
                .isDisjoint(with: changed)
            {
                manifests[directory] = manifest
            }
        }

        let requested = Set(initial).union(changed)
        let configured = Set(manifests.flatMap { directory, manifest in
            manifest.configuredTargetCandidates(in: directory)
        }).subtracting(requested).sorted()
        let modulePaths = Self.rustContextPaths(
            for: directories, guesses: guesses, excluding: requested.union(configured)
        )
        let remainingTexts = Self.maximumRustContextTexts - texts.count
        let additional = Array((configured + modulePaths).prefix(Self.maximumRustContextPaths - initial.count))
        if remainingTexts > 0, !additional.isEmpty {
            let found = try await optionalSourceTexts(
                additional,
                source: source,
                runner: runner,
                limit: byteLimit,
                fallbackLanguage: .rust,
                maximumTexts: remainingTexts
            )
            for (path, text) in found {
                texts[path] = text
            }
        }

        return try Self.rustRevisionContexts(manifests: manifests, guesses: guesses, texts: texts, changed: changed)
    }

    private static func rustRevisionContexts(
        manifests: [String: RustCargoManifest],
        guesses: [String: Set<String>],
        texts: [String: String],
        changed: Set<String>
    ) throws -> [String: RustModules.RevisionContext] {
        let files = Set(texts.keys).union(changed)
        var contexts: [String: RustModules.RevisionContext] = [:]
        for directory in Set(guesses.keys).union(manifests.keys) {
            try Task.checkCancellation()
            var context = RustModules.RevisionContext()
            var paths = guesses[directory, default: []].union(Self.rustPackagePaths(of: directory))
            if let manifest = manifests[directory] {
                context.libraryNames[directory] = manifest.libraryName
                if let library = manifest.libraryRoot(in: directory, files: files) {
                    context.libraryRoots = [directory: library]
                }
                let targets = manifest.targets(in: directory, files: files)
                if !targets.isEmpty {
                    context.targetPackages = Dictionary(uniqueKeysWithValues: targets.map { ($0, directory) })
                    paths.formUnion(targets)
                }
            }
            for path in paths.sorted() where path.hasSuffix(".rs") {
                if let text = texts[path] {
                    context.modules[path] = RustModules.moduleDeclarations(in: text)
                }
            }
            if !context.modules.isEmpty || !context.libraryNames.isEmpty
                || context.libraryRoots != nil || context.targetPackages != nil
            {
                contexts[directory] = context
            }
        }
        return contexts
    }

    private static func rustModuleGuesses(for changed: Set<String>) -> [String: Set<String>] {
        var guesses: [String: Set<String>] = [:]
        for path in changed {
            for directory in RustModules.packageSources(ofFile: path) {
                let prefix = directory + "/"
                if path.hasPrefix(prefix) {
                    var stem = directory
                    for component in path.dropFirst(prefix.count).split(separator: "/").dropLast() {
                        stem += "/" + component
                        guesses[directory, default: []].formUnion([stem + ".rs", stem + "/mod.rs"])
                    }
                } else {
                    let package = String(directory.dropLast(3))
                    if !package.isEmpty, path.hasPrefix(package) {
                        guesses[directory, default: []].insert(package + "main.rs")
                    }
                }
                if guesses[directory] == nil {
                    guesses[directory] = []
                }
            }
        }
        return guesses
    }

    /// Ask about the nearest additional manifests for each changed file before walking to higher ancestors.
    static func rustAncestorManifests(
        of changed: Set<String>, excluding: Set<String>, maximum: Int
    ) -> [String] {
        guard maximum > 0 else { return [] }
        var directories = changed.sorted().map { $0.split(separator: "/").dropLast() }
        var seen = excluding
        var paths: [String] = []
        while !directories.isEmpty {
            for directory in directories {
                let path = (directory + ["Cargo.toml"]).joined(separator: "/")
                if seen.insert(path).inserted {
                    paths.append(path)
                    if paths.count == maximum {
                        return paths
                    }
                }
            }
            directories = directories.compactMap { $0.isEmpty ? nil : $0.dropLast() }
        }
        return paths
    }

    /// The crate roots in a package's source directory, then its manifest.
    private static func rustPackagePaths(of directory: String) -> [String] {
        [directory + "/lib.rs", directory + "/main.rs", String(directory.dropLast(3)) + "Cargo.toml"]
    }

    /// Ask about roots and the manifest together for each package, so manifests cannot exhaust the text budget
    /// before any crate root is loaded. Then ask about module files in turns, nearest the root first.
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
        directories.flatMap(rustPackagePaths(of:)).forEach(add)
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
        let conventional = RustModules.packageSources(ofFile: snapshot.path)
        var combined = RustModules.RevisionContext()
        for directory in contexts.keys.sorted() {
            guard let context = contexts[directory],
                  conventional.contains(directory) || context.targetPackages?[snapshot.path] != nil
            else { continue }
            combined.merge(context)
        }
        return combined == RustModules.RevisionContext()
            ? snapshot : snapshot.with(rustRevisionContext: combined)
    }
}
