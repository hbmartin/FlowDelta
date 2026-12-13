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
        var packageFiles: [String: Set<String>] = [:]
        for snapshot in rust {
            for directory in RustModules.packageSources(ofFile: snapshot.path) {
                packageFiles[directory, default: []].insert(snapshot.path)
                candidates[directory, default: []].formUnion(Self.rustPackagePaths(of: directory))
                let prefix = directory + "/"
                if snapshot.path.hasPrefix(prefix) {
                    var stem = directory
                    for component in snapshot.path.dropFirst(prefix.count).split(separator: "/").dropLast() {
                        stem += "/" + component
                        guesses[directory, default: []].formUnion([stem + ".rs", stem + "/mod.rs"])
                    }
                } else {
                    let package = String(directory.dropLast(3))
                    if !package.isEmpty, snapshot.path.hasPrefix(package) {
                        guesses[directory, default: []].insert(package + "main.rs")
                    }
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
                    let manifest = RustCargoManifest(text)
                    context.libraryNames[directory] = manifest.libraryName
                    let targets = manifest.targets(
                        in: directory, files: packageFiles[directory, default: []].union(paths)
                    )
                    if !targets.isEmpty {
                        context.targetPackages = Dictionary(uniqueKeysWithValues: targets.map { ($0, directory) })
                    }
                } else {
                    context.modules[path] = RustModules.moduleDeclarations(in: text)
                }
            }
            if !context.modules.isEmpty || !context.libraryNames.isEmpty || context.targetPackages != nil {
                result[directory] = context
            }
        }
        return result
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
        var combined = RustModules.RevisionContext()
        for directory in RustModules.packageSources(ofFile: snapshot.path).sorted() {
            guard let context = contexts[directory] else { continue }
            combined.modules.merge(context.modules) { first, _ in first }
            combined.libraryNames.merge(context.libraryNames) { first, _ in first }
            if let targets = context.targetPackages {
                combined.targetPackages = (combined.targetPackages ?? [:]).merging(targets) { _, nested in nested }
            }
        }
        return combined.modules.isEmpty && combined.libraryNames.isEmpty && combined.targetPackages == nil
            ? snapshot : snapshot.with(rustRevisionContext: combined)
    }
}
