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
        var deferred: [String: DeferredSourceText] = [:]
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
        var read = Self.rustManifests(in: files)
        let workspaces = Set(read.compactMap { path, manifest in
            Self.rustExplicitWorkspace(manifest, from: path)
        }).subtracting(files.checked).sorted()
        try await readRustContext(workspaces, source: source, runner: runner, limit: byteLimit, files: &files)
        read = Self.rustManifests(in: files)
        var manifests: [String: RustCargoManifest] = [:]
        for (path, var manifest) in read {
            let directory = String(path.dropLast("Cargo.toml".count)) + "src"
            guard conventional.contains(directory) || !manifest.configuredTargetCandidates(in: directory).isEmpty
            else { continue }
            if manifest.inheritsEdition {
                manifest.inheritedEdition = Self.rustWorkspaceEdition(for: manifest, at: path, in: read)
            }
            manifests[directory] = manifest
        }

        let packages = Set(read.filter(\.value.isPackage).keys.map { $0.dropLast("Cargo.toml".count) })
        let isNear = { (path: String) in Self.rustTargetNear(path, changed: changed, packages: packages) }
        let configured = Dictionary(grouping: Set(manifests.flatMap { directory, manifest in
            manifest.configuredTargetCandidates(in: directory)
        }).sorted(), by: isNear)
        let near = configured[true, default: []]
        try await readRustContext(near, source: source, runner: runner, limit: byteLimit, files: &files)
        // A far target reaches a changed file only through a path attribute, so far roots get at most half of what
        // is left, and the changed crate's own module files keep the rest.
        let far = configured[false, default: []]
        let initialFar = far.filter { !files.checked.contains($0) }.prefix(files.remainingPaths / 2)
        let reserved = files.remainingTexts - files.remainingTexts / 2
        try await readRustContext(
            Array(initialFar), source: source, runner: runner, limit: byteLimit, files: &files, reservingTexts: reserved
        )
        let targets = RustTargetPlan(manifests: manifests, near: Set(near), far: far)
        let descendants = try await rustTargetDescendants(
            targets: targets,
            guesses: guesses,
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

    private static func rustManifests(in files: RustContextFiles) -> [String: RustCargoManifest] {
        files.texts.filter { $0.key == "Cargo.toml" || $0.key.hasSuffix("/Cargo.toml") }
            .mapValues(RustCargoManifest.init)
    }

    private static func rustExplicitWorkspace(_ manifest: RustCargoManifest, from path: String) -> String? {
        guard manifest.inheritsEdition, let workspace = manifest.explicitWorkspace,
              !workspace.hasPrefix("/"), !workspace.contains("\\"), !workspace.utf8.contains(0)
        else { return nil }
        var directory = Array(path.split(separator: "/").dropLast())
        for part in workspace.split(separator: "/") where part != "." {
            if part == ".." {
                guard !directory.isEmpty else { return nil }
                directory.removeLast()
            } else {
                directory.append(part)
            }
        }
        return (directory + ["Cargo.toml"]).joined(separator: "/")
    }

    private static func rustWorkspaceEdition(
        for manifest: RustCargoManifest, at path: String, in manifests: [String: RustCargoManifest]
    ) -> Int? {
        if manifest.explicitWorkspace != nil {
            return rustExplicitWorkspace(manifest, from: path).flatMap { manifests[$0]?.workspaceEdition }
        }
        var directory = Array(path.split(separator: "/").dropLast())
        while true {
            let ancestor = (directory + ["Cargo.toml"]).joined(separator: "/")
            if let workspace = manifests[ancestor], workspace.isWorkspace {
                return workspace.workspaceEdition
            }
            guard !directory.isEmpty else { return nil }
            directory.removeLast()
        }
    }

    private func readRustContext(
        _ paths: [String],
        source: Source,
        runner: GitCommandRunner,
        limit: Int,
        files: inout RustContextFiles,
        reservingTexts reservedTexts: Int = 0
    ) async throws {
        try await readDeferredRustTexts(
            paths, source: source, runner: runner, limit: limit, files: &files, reservingTexts: reservedTexts
        )
        let checked = files.checked
        let paths = Array(paths.lazy.filter { !checked.contains($0) }.prefix(files.remainingPaths))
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
            maximumTexts: max(0, files.remainingTexts - reservedTexts),
            retainDeferredTexts: true
        )
        files.verified.formUnion(batch.verified)
        files.existing.formUnion(batch.existing)
        files.deferred.merge(batch.deferred) { first, _ in first }
        for (path, text) in batch.texts {
            files.texts[path] = text
        }
    }

    private func readDeferredRustTexts(
        _ paths: [String],
        source: Source,
        runner: GitCommandRunner,
        limit: Int,
        files: inout RustContextFiles,
        reservingTexts: Int
    ) async throws {
        let count = max(0, files.remainingTexts - reservingTexts)
        guard count > 0, !files.deferred.isEmpty else { return }
        let retry = paths.filter { files.deferred[$0] != nil }.prefix(count)
        guard !retry.isEmpty else { return }
        try Task.checkCancellation()
        let entries = retry.compactMap { files.deferred.removeValue(forKey: $0) }
        if source == .workingTree {
            let safe = Self.rustPaths(Array(retry), inside: topLevel)
            let batch = try await optionalSourceBatch(
                safe, source: source, runner: runner, limit: limit, fallbackLanguage: .rust, maximumTexts: count
            )
            for (path, text) in batch.texts {
                files.texts[path] = text
            }
        } else {
            let blobs = entries.compactMap { entry in
                if case let .blob(request) = entry {
                    return request
                }
                return nil
            }
            do {
                let texts = try await GitObjectBatch(runner: runner, repositoryURL: topLevel).texts(
                    for: blobs, limit: limit
                )
                for (blob, text) in zip(blobs, texts) {
                    files.texts[blob.path] = text
                }
            } catch let error where !(error is CancellationError) {
                // Optional context can be unavailable even after its path has been verified.
            }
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

    private struct RustTarget: Hashable {
        let directory: String
        let path: String
        let near: Bool
    }

    private struct RustTargetPlan {
        let manifests: [String: RustCargoManifest]
        let near: Set<String>
        let far: [String]

        func ready(in files: RustContextFiles, changed: Set<String>) -> [RustTarget] {
            manifests.keys.sorted().flatMap { directory -> [RustTarget] in
                guard let manifest = manifests[directory] else { return [] }
                return manifest.configuredTargets(in: directory, files: files.existing, verified: files.verified)
                    .filter { changed.contains($0) || files.texts[$0] != nil }.sorted()
                    .map { .init(directory: directory, path: $0, near: near.contains($0)) }
            }
        }
    }

    private struct RustTargetSearch {
        var pending: [RustModules.ModuleFile] = []
        var preferred: [RustModules.ModuleFileChild] = []
        var farExplicit: [RustModules.ModuleFileChild] = []
        var deferred: [RustModules.ModuleFileChild] = []
        var visited: Set<RustModules.ModuleFile> = []
        var reached = RustTargetDescendants()
    }

    /// Each round gives every target a chance to advance. Follow paths toward a changed file, and explicit paths of
    /// targets near one, before module guesses, then spend the remaining budget on possible indirect path overrides.
    private func rustTargetDescendants(
        targets plan: RustTargetPlan,
        guesses: [String: Set<String>],
        snapshots: [SourceSnapshot],
        source: Source,
        runner: GitCommandRunner,
        limit: Int,
        files: inout RustContextFiles
    ) async throws -> [String: RustTargetDescendants] {
        let changed = Dictionary(snapshots.map { ($0.path, $0.text) }, uniquingKeysWith: { first, _ in first })
        let changedPaths = Set(changed.keys)
        var targets: [RustTarget] = []
        var searches: [RustTargetSearch] = []
        var seeded: Set<RustTarget> = []
        func seed(_ ready: [RustTarget]) {
            for target in ready where seeded.insert(target).inserted {
                targets.append(target)
                searches.append(.init(pending: [.init(root: target.path)]))
            }
        }
        seed(plan.ready(in: files, changed: changedPaths))
        var unreadFar = plan.far.filter { files.deferred[$0] != nil }[...]
        var unprobedFar = plan.far.filter { !files.checked.contains($0) }[...]
        var guessed = false
        while true {
            try Task.checkCancellation()
            for index in searches.indices {
                Self.rustExpandTargets(&searches[index], near: targets[index].near, changed: changed, files: &files)
            }
            var probes = Self.rustTargetRound(in: &searches, queue: \.preferred)
            if probes.isEmpty {
                if !guessed {
                    let checked = files.checked.subtracting(files.deferred.keys)
                    let paths = Self.rustContextPaths(
                        for: guesses.keys.sorted(), guesses: guesses, excluding: checked
                    )
                    try await readRustContext(
                        paths, source: source, runner: runner, limit: limit, files: &files
                    )
                    guessed = true
                    seed(plan.ready(in: files, changed: changedPaths))
                    continue
                }
                probes = Self.rustTargetRound(in: &searches, queue: \.farExplicit)
            }
            if probes.isEmpty {
                if files.remainingTexts > 0, !unreadFar.isEmpty || files.remainingPaths > 0 && !unprobedFar.isEmpty {
                    let unread = unreadFar.prefix(8)
                    let additional = unprobedFar.prefix(min(8 - unread.count, files.remainingPaths))
                    let roots = Array(unread) + additional
                    unreadFar = unreadFar.dropFirst(unread.count)
                    unprobedFar = unprobedFar.dropFirst(additional.count)
                    try await readRustContext(roots, source: source, runner: runner, limit: limit, files: &files)
                    seed(plan.ready(in: files, changed: changedPaths))
                    continue
                }
                probes = Self.rustTargetRound(in: &searches, queue: \.deferred)
            }
            guard !probes.isEmpty else { break }
            let paths = Self.rustChildProbes(probes.map(\.child), files: files)
            try await readRustContext(paths, source: source, runner: runner, limit: limit, files: &files)
            for (index, child) in probes {
                guard child.files.allSatisfy({ files.verified.contains($0.path) }) else { continue }
                if let target = child.resolve(in: files.existing) {
                    searches[index].pending.append(target)
                } else {
                    searches[index].reached.unavailable.formUnion(child.files.map(\.path).filter {
                        files.existing.contains($0) && changed[$0] == nil && files.texts[$0] == nil
                    })
                }
            }
        }

        var result: [String: RustTargetDescendants] = [:]
        let final = Set(plan.ready(in: files, changed: changedPaths))
        for (target, search) in zip(targets, searches)
            where final.contains(target) && !search.reached.modules.isDisjoint(with: changedPaths)
        {
            result[target.directory, default: .init()].modules.formUnion(search.reached.modules)
            result[target.directory, default: .init()].unavailable.formUnion(search.reached.unavailable)
        }
        return result
    }

    /// Far explicit paths wait until the module guesses have been read, then run ahead of conventional children.
    private static func rustExpandTargets(
        _ search: inout RustTargetSearch, near: Bool, changed: [String: String], files: inout RustContextFiles
    ) {
        for file in search.pending where search.visited.insert(file).inserted {
            let path = file.path
            if files.declarations[path] == nil, let text = changed[path] ?? files.texts[path] {
                files.declarations[path] = RustModules.moduleDeclarations(in: text)
            }
            guard let contents = files.declarations[path] else { continue }
            search.reached.modules.insert(path)
            for child in file.children(in: contents).reversed() {
                let promising = (near && child.files.count == 1) || child.files.contains { file in
                    let below = file.path.dropLast(3) + "/"
                    return changed[file.path] != nil || changed.keys.contains { $0.hasPrefix(below) }
                }
                if promising {
                    search.preferred.append(child)
                } else if child.files.count == 1 {
                    search.farExplicit.append(child)
                } else {
                    search.deferred.append(child)
                }
            }
        }
        search.pending.removeAll(keepingCapacity: true)
    }

    private static func rustTargetRound(
        in searches: inout [RustTargetSearch], queue: WritableKeyPath<RustTargetSearch, [RustModules.ModuleFileChild]>
    ) -> [(index: Int, child: RustModules.ModuleFileChild)] {
        searches.indices.flatMap { index in
            let count = min(8, searches[index][keyPath: queue].count)
            return (0 ..< count).compactMap { _ in
                searches[index][keyPath: queue].popLast().map { (index, $0) }
            }
        }
    }

    /// Directory and package boundaries prioritize target probes. Path attributes can cross either boundary.
    private static func rustTargetNear(_ target: String, changed: Set<String>, packages: Set<Substring>) -> Bool {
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
        var seen = files.checked.subtracting(files.deferred.keys)
        var newPaths = 0
        for child in children {
            let unchecked = child.files.map(\.path).filter { !seen.contains($0) }
            let additional = unchecked.count { !files.checked.contains($0) }
            guard newPaths + additional <= files.remainingPaths else { continue }
            newPaths += additional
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
            guard guesses[directory] != nil || !reached.modules.isEmpty else { continue }
            var paths = guesses[directory, default: []].union(Self.rustPackagePaths(of: directory))
                .union(reached.modules)
            if let manifest = manifests[directory] {
                context.libraryNames[directory] = manifest.libraryName
                context.editions = manifest.edition.map { [directory: $0] }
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

    /// Preserve some nearby manifest probes under `src` even when speculative module paths fill the budget.
    static func rustInitialContextPaths(for changed: Set<String>, guesses: [String: Set<String>]) -> [String] {
        let first = rustContextPaths(for: guesses.keys.sorted(), guesses: [:], excluding: changed)
        let ancestors = rustAncestorManifests(of: changed, excluding: Set(first), maximum: .max)
        let inSource = { (path: String) in path.split(separator: "/").dropLast().contains("src") }
        var counts: [String: Int] = [:]
        for file in changed {
            var directory = file.split(separator: "/").dropLast()
            while !directory.isEmpty {
                counts[(directory + ["Cargo.toml"]).joined(separator: "/"), default: 0] += 1
                directory = directory.dropLast()
            }
        }
        let inside = ancestors.filter(inSource).enumerated().sorted {
            (-(counts[$0.element] ?? 0), $0.offset) < (-(counts[$1.element] ?? 0), $1.offset)
        }.map(\.element)
        let room = maximumRustContextPaths - first.count
        let reserved = min(32, inside.count, room)
        let outside = ancestors.filter { !inSource($0) }.prefix(room - reserved)
        let demand = Set(guesses.values.joined()).subtracting(changed).subtracting(first).count
        let count = max(reserved, room - outside.count - demand)
        return first + outside + inside.prefix(count)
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
