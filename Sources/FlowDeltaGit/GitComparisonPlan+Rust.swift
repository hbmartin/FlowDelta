import FlowDeltaCore
import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

extension GitComparisonPlan {
    /// How many unchanged paths a comparison side asks about, and how many of those that exist it reads.
    static let maximumRustContextPaths = 2048
    static let maximumRustContextTexts = 192

    struct RustPackageContext {
        let context: RustModules.RevisionContext
        let descendants: Set<String>
    }

    private struct RustContextFiles {
        var existing: Set<String>
        var checked: Set<String>
        var verified: Set<String>
        var declarations: [String: RustModules.ModuleDeclarations] = [:]
        var texts: [String: String] = [:]
        var probes = 0

        var remainingPaths: Int {
            maximumRustContextPaths - probes
        }

        var remainingTexts: Int {
            maximumRustContextTexts - texts.count
        }

        init(changed: Set<String>) {
            existing = changed
            checked = changed
            verified = changed
        }
    }

    /// Cargo ownership evidence read from the comparison side it describes.
    func supplementalRustContext(
        in snapshots: [SourceSnapshot], source: Source, runner: GitCommandRunner, limit: Int
    ) async throws -> [String: RustPackageContext] {
        let rust = snapshots.filter { $0.language == .rust }
        let changed = Set(rust.map(\.path))
        guard !changed.isEmpty else { return [:] }

        let guesses = Self.rustModuleGuesses(for: changed)
        let directories = guesses.keys.sorted()
        let byteLimit = min(limit, 65536)
        var files = RustContextFiles(changed: changed)
        try await readRustContext(
            Self.rustInitialContextPaths(for: changed, guesses: guesses),
            source: source,
            runner: runner,
            limit: byteLimit,
            files: &files
        )

        let conventional = Set(directories)
        let read = files.texts.filter { $0.key == "Cargo.toml" || $0.key.hasSuffix("/Cargo.toml") }
            .mapValues(RustCargoManifest.init)
        let packages = Set(read.filter(\.value.isPackage).keys.map { $0.dropLast("Cargo.toml".count) })
        var manifests: [String: RustCargoManifest] = [:]
        var owners: Set<String> = []
        for (path, manifest) in read {
            let directory = String(path.dropLast("Cargo.toml".count)) + "src"
            let owning = manifest.configuredTargetCandidates(in: directory).filter {
                Self.rustTarget($0, couldOwnAnyOf: changed, packages: packages)
            }
            if conventional.contains(directory) || !owning.isEmpty {
                manifests[directory] = manifest
                owners.formUnion(owning)
            }
        }

        let configured = Set(manifests.flatMap { directory, manifest in
            manifest.configuredTargetCandidates(in: directory)
        }).subtracting(files.checked).sorted()
        let modulePaths = Self.rustContextPaths(
            for: directories, guesses: guesses, excluding: files.checked.union(configured)
        )
        try await readRustContext(
            configured + modulePaths,
            source: source,
            runner: runner,
            limit: byteLimit,
            files: &files
        )

        let descendants = try await rustTargetDescendants(
            manifests: manifests,
            owners: owners,
            snapshots: rust,
            source: source,
            runner: runner,
            limit: byteLimit,
            files: &files
        )
        return try Self.rustRevisionContexts(
            manifests: manifests, guesses: guesses, files: files, descendants: descendants
        )
    }

    private func readRustContext(
        _ paths: [String], source: Source, runner: GitCommandRunner, limit: Int, files: inout RustContextFiles
    ) async throws {
        let paths = Array(paths.prefix(files.remainingPaths))
        guard !paths.isEmpty else { return }
        files.checked.formUnion(paths)
        files.probes += paths.count
        let safe = source == .workingTree ? Self.rustPaths(paths, inside: topLevel) : paths
        let batch = try await optionalSourceBatch(
            safe,
            source: source,
            runner: runner,
            limit: limit,
            fallbackLanguage: .rust,
            maximumTexts: files.remainingTexts
        )
        files.verified.formUnion(batch.verified)
        files.existing.formUnion(batch.existing)
        for (path, text) in batch.texts {
            files.texts[path] = text
        }
    }

    /// The working-tree paths whose directories really lie inside `root` once every symbolic link is followed. Real
    /// paths are compared as they are, since standardizing one drops `/private` on macOS only when it exists.
    private static func rustPaths(_ paths: [String], inside root: URL) -> [String] {
        guard let real = realPath(root.path) else { return [] }
        let rootComponents = real.split(separator: "/")
        var inside: [Substring: Bool] = [:]
        return paths.filter { path in
            let directory = path.lastIndex(of: "/").map { path[..<$0] } ?? ""
            if let known = inside[directory] {
                return known
            }
            let result = realComponents(of: directory, in: root, real: real)?.starts(with: rootComponents) == true
            inside[directory] = result
            return result
        }
    }

    /// The components of `directory` below `root` with every link followed. A directory that does not exist cannot
    /// be a link, so the real path of its nearest existing ancestor comes first, then the names after it that do not
    /// exist. Nil when that ancestor is a link that leads nowhere, or a missing name would leave its parent.
    private static func realComponents(of directory: Substring, in root: URL, real: String) -> [Substring]? {
        var existing = directory.split(separator: "/")
        var missing: [Substring] = []
        var status = stat()
        func path(_ parts: [Substring]) -> String {
            root.appendingPathComponent(parts.joined(separator: "/")).path
        }
        while let last = existing.last, lstat(path(existing), &status) != 0 {
            missing.insert(last, at: 0)
            existing.removeLast()
        }
        guard !missing.contains(where: { $0 == "." || $0 == ".." }),
              let base = existing.isEmpty ? real : realPath(path(existing))
        else { return nil }
        return base.split(separator: "/") + missing
    }

    /// `path` with every symbolic link resolved, or nil when it does not exist.
    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private struct RustTargetDescendants {
        var modules: Set<String> = []
        var unavailable: Set<String> = []
    }

    private struct RustTargetModule: Hashable {
        let directory: String
        let file: RustModules.ModuleFile
    }

    /// Walks down from each configured target that could own a changed file, reading module files as it goes.
    private func rustTargetDescendants(
        manifests: [String: RustCargoManifest],
        owners: Set<String>,
        snapshots: [SourceSnapshot],
        source: Source,
        runner: GitCommandRunner,
        limit: Int,
        files: inout RustContextFiles
    ) async throws -> [String: RustTargetDescendants] {
        var pending = manifests.keys.sorted().flatMap { directory -> [RustTargetModule] in
            guard let manifest = manifests[directory] else { return [] }
            let configured = manifest.configuredTargetCandidates(in: directory).intersection(owners)
            return manifest.targets(in: directory, files: files.existing).intersection(configured)
                .sorted().map { .init(directory: directory, file: .init(root: $0)) }
        }
        let changed = Dictionary(snapshots.map { ($0.path, $0.text) }, uniquingKeysWith: { first, _ in first })
        var visited: Set<RustTargetModule> = []
        var result: [String: RustTargetDescendants] = [:]
        while !pending.isEmpty {
            try Task.checkCancellation()
            var candidates: [(String, RustModules.ModuleFileChild)] = []
            for entry in pending where visited.insert(entry).inserted {
                let path = entry.file.path
                if files.declarations[path] == nil, let text = changed[path] ?? files.texts[path] {
                    files.declarations[path] = RustModules.moduleDeclarations(in: text)
                }
                guard let contents = files.declarations[path] else { continue }
                result[entry.directory, default: .init()].modules.insert(path)
                candidates.append(contentsOf: entry.file.children(in: contents).map { (entry.directory, $0) })
            }

            let probes = Self.rustChildProbes(candidates.map(\.1), files: files)
            try await readRustContext(probes, source: source, runner: runner, limit: limit, files: &files)
            pending = candidates.compactMap { directory, child in
                guard child.files.allSatisfy({ files.verified.contains($0.path) }) else { return nil }
                if let target = child.resolve(in: files.existing) {
                    return .init(directory: directory, file: target)
                }
                let unavailable = child.files.map(\.path).filter {
                    files.existing.contains($0) && changed[$0] == nil && files.texts[$0] == nil
                }
                result[directory, default: .init()].unavailable.formUnion(unavailable)
                return nil
            }
        }
        return result
    }

    /// Whether a configured target could own one of the changed files: it is one of them, or one lies below the
    /// target's directory with no other package's manifest in between, as a target at the top of a package owns none
    /// of a nested package's files. `packages` holds the directory prefix of every package manifest read.
    private static func rustTarget(
        _ target: String, couldOwnAnyOf changed: Set<String>, packages: Set<Substring>
    ) -> Bool {
        let prefix = target.lastIndex(of: "/").map { target[...$0] } ?? ""
        let nested = packages.filter { $0.count > prefix.count && $0.hasPrefix(prefix) }
        return changed.contains { file in
            file == target || file.hasPrefix(prefix) && !nested.contains { file.hasPrefix($0) }
        }
    }

    private static func rustChildProbes(
        _ children: [RustModules.ModuleFileChild], files: RustContextFiles
    ) -> [String] {
        var probes: [String] = []
        var seen = files.checked
        for child in children {
            let unchecked = child.files.map(\.path).filter { !seen.contains($0) }
            guard probes.count + unchecked.count <= files.remainingPaths else { continue }
            probes.append(contentsOf: unchecked)
            seen.formUnion(unchecked)
        }
        return probes
    }

    private static func rustRevisionContexts(
        manifests: [String: RustCargoManifest],
        guesses: [String: Set<String>],
        files: RustContextFiles,
        descendants: [String: RustTargetDescendants]
    ) throws -> [String: RustPackageContext] {
        var contexts: [String: RustPackageContext] = [:]
        for directory in Set(guesses.keys).union(manifests.keys) {
            try Task.checkCancellation()
            var context = RustModules.RevisionContext()
            let reached = descendants[directory, default: .init()]
            var paths = guesses[directory, default: []].union(Self.rustPackagePaths(of: directory))
                .union(reached.modules)
            if let manifest = manifests[directory] {
                context.libraryNames[directory] = manifest.libraryName
                if let library = manifest.libraryRoot(in: directory, files: files.existing) {
                    context.libraryRoots = [directory: library]
                }
                let targets = manifest.targets(in: directory, files: files.existing)
                if !targets.isEmpty {
                    context.targetPackages = Dictionary(uniqueKeysWithValues: targets.map { ($0, directory) })
                    paths.formUnion(targets)
                }
            }
            for path in paths.sorted() where !path.hasSuffix("/Cargo.toml") && path != "Cargo.toml" {
                if let text = files.texts[path] {
                    context.modules[path] = files.declarations[path] ?? RustModules.moduleDeclarations(in: text)
                }
            }
            if !reached.unavailable.isEmpty {
                context.unavailableModulePaths = reached.unavailable.sorted()
            }
            if context != RustModules.RevisionContext() {
                contexts[directory] = .init(context: context, descendants: reached.modules)
            }
        }
        return contexts
    }

    static func rustModuleGuesses(for changed: Set<String>) -> [String: Set<String>] {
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

    /// The paths asked about before any manifest is read: each package's crate roots and manifest, then the changed
    /// files' ancestor manifests. Every ancestor outside a source directory is asked about, while those inside one,
    /// where a nested package is rare, share what is left after the module guesses asked about next.
    static func rustInitialContextPaths(for changed: Set<String>, guesses: [String: Set<String>]) -> [String] {
        let first = rustContextPaths(for: guesses.keys.sorted(), guesses: [:], excluding: changed)
        let ancestors = rustAncestorManifests(of: changed, excluding: Set(first), maximum: .max)
        let inSource = { (path: String) in path.split(separator: "/").dropLast().contains("src") }
        let room = maximumRustContextPaths - first.count
        let outside = ancestors.filter { !inSource($0) }.prefix(room)
        let demand = Set(guesses.values.joined()).subtracting(changed).subtracting(first).count
        return first + outside + ancestors.filter(inSource).prefix(max(0, room - outside.count - demand))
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

    static func attachRustContext(_ contexts: [String: RustPackageContext], to snapshot: SourceSnapshot)
        -> SourceSnapshot
    {
        guard snapshot.language == .rust else { return snapshot }
        let conventional = RustModules.packageSources(ofFile: snapshot.path)
        var combined = RustModules.RevisionContext()
        for directory in contexts.keys.sorted() {
            guard let package = contexts[directory],
                  conventional.contains(directory) || package.context.targetPackages?[snapshot.path] != nil
                  || package.descendants.contains(snapshot.path)
            else { continue }
            combined.merge(package.context)
        }
        return combined == RustModules.RevisionContext()
            ? snapshot : snapshot.with(rustRevisionContext: combined)
    }
}
