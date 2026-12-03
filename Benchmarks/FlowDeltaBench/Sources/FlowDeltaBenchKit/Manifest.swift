import Foundation

/// The committed list of datasets: where each comes from, the exact version and checksum to fetch, and its license.
public struct BenchManifest: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let datasets: [DatasetEntry]

    public init(schemaVersion: Int = BenchManifest.currentSchemaVersion, datasets: [DatasetEntry]) {
        self.schemaVersion = schemaVersion
        self.datasets = datasets
    }

    public static func load(from url: URL) throws -> BenchManifest {
        try JSONDecoder().decode(BenchManifest.self, from: Data(contentsOf: url))
    }

    /// The dataset named `id`, or every dataset when `id` is nil.
    public func datasets(matching id: String?) throws -> [DatasetEntry] {
        guard let id else { return datasets }
        guard let dataset = datasets.first(where: { $0.id == id }) else {
            throw ManifestError(problems: [
                "unknown dataset '\(id)'; known datasets: \(datasets.map(\.id).joined(separator: ", "))"
            ])
        }
        return [dataset]
    }

    /// Checks every rule at once and throws all the problems it finds.
    public func validate() throws {
        var problems: [String] = []
        if schemaVersion != Self.currentSchemaVersion {
            problems.append("schemaVersion \(schemaVersion) is not \(Self.currentSchemaVersion)")
        }
        var seen: Set<String> = []
        for dataset in datasets {
            if !seen.insert(dataset.id).inserted {
                problems.append("dataset '\(dataset.id)' is listed more than once")
            }
            problems += dataset.problems()
        }
        if !problems.isEmpty {
            throw ManifestError(problems: problems)
        }
    }
}

/// A manifest that breaks its rules, or a lookup of a dataset it does not list.
public struct ManifestError: Error, Hashable, Sendable, CustomStringConvertible {
    public let problems: [String]

    public var description: String {
        "datasets.json: " + problems.joined(separator: "; ")
    }
}

public struct DatasetEntry: Codable, Hashable, Sendable {
    public enum Status: String, Codable, Hashable, Sendable {
        /// Fetched and run.
        case active
        /// Listed for its license and source, but not run; `skipReason` says why.
        case stub
    }

    public enum Kind: String, Codable, Hashable, Sendable {
        /// Pinned archives or files downloaded into the data directory.
        case download
        /// Pinned archives plus bare clones of the repositories their cases come from.
        case downloadWithRepositories = "download-with-repositories"
        /// Commits of the repository that holds this package, which need no download.
        case repositoryHistory = "repository-history"
    }

    /// A short lowercase name, used on the command line and as the data directory name.
    public let id: String
    public let name: String
    public let status: Status
    public let kind: Kind
    public let languages: [String]
    /// What FlowDelta is measured on, in words.
    public let metrics: [String]
    /// A link to the canonical source.
    public let source: String
    /// The pinned version: a commit, tag or dataset revision.
    public let version: String?
    public let license: DatasetLicense
    public let citation: String?
    public let notes: String?
    /// Why a stub is not run.
    public let skipReason: String?
    public let artifacts: [DatasetArtifact]?
    public let repositories: [DatasetRepository]?
    /// Pairs of commits of this repository that touch disjoint files, combined into one tangled change.
    public let tangles: [[String]]?

    /// The rules this entry breaks, each naming the entry.
    func problems() -> [String] {
        var problems: [String] = []
        let name = "dataset '\(id)'"
        if id.isEmpty || !id.allSatisfy({ ("a" ... "z").contains($0) || ("0" ... "9").contains($0) || $0 == "-" }) {
            problems.append("\(name) needs a lowercase identifier of letters, digits and hyphens")
        }
        if !source.hasPrefix("https://") {
            problems.append("\(name) needs an https source link")
        }
        if license.name.isEmpty {
            problems.append("\(name) needs a license name")
        }
        switch status {
        case .stub:
            if skipReason?.isEmpty ?? true {
                problems.append("\(name) is a stub without a skip reason")
            }
        case .active:
            if license.spdx == nil || license.url == nil {
                problems.append("\(name) is active, so its license needs an SPDX identifier and a link")
            }
            problems += activeProblems(name: name)
        }
        for artifact in artifacts ?? [] {
            problems += artifact.problems(in: name)
        }
        for repository in repositories ?? [] {
            if !repository.url.hasPrefix("https://") {
                problems.append("\(name) repository '\(repository.name)' needs an https URL")
            }
            if !isPlainName(repository.name) {
                problems.append("\(name) repository '\(repository.name)' needs a plain directory name")
            }
        }
        return problems
    }

    private func activeProblems(name: String) -> [String] {
        switch kind {
        case .download:
            return (artifacts ?? []).isEmpty ? ["\(name) is a download without artifacts"] : []
        case .downloadWithRepositories:
            return (artifacts ?? []).isEmpty || (repositories ?? []).isEmpty
                ? ["\(name) needs artifacts and repositories"] : []
        case .repositoryHistory:
            let tangles = tangles ?? []
            if tangles.isEmpty {
                return ["\(name) needs tangles"]
            }
            let commit = /^[0-9a-f]{40}$/
            if tangles.contains(where: { $0.count < 2 || $0.contains { (try? commit.wholeMatch(in: $0)) == nil } }) {
                return ["\(name) tangles need two or more full commit IDs each"]
            }
            return []
        }
    }
}

public struct DatasetLicense: Codable, Hashable, Sendable {
    /// The SPDX identifier, when the license has one.
    public let spdx: String?
    public let name: String
    /// A link to the license text at the pinned version.
    public let url: String?
    /// How and when the license was checked, and anything a user of the data must know.
    public let notes: String?
}

public struct DatasetArtifact: Codable, Hashable, Sendable {
    public enum Format: String, Codable, Hashable, Sendable {
        /// Stored as downloaded, under `fileName`.
        case file
        /// A gzip-compressed tar archive, extracted into a fresh directory.
        case tarGzip = "tar.gz"
    }

    /// The artifact's directory name under the dataset's data directory.
    public let name: String
    public let url: String
    /// The lowercase hexadecimal SHA-256 of the downloaded bytes.
    public let sha256: String
    public let format: Format
    /// The name a `file` artifact is stored under; defaults to the last component of the URL.
    public let fileName: String?

    public var storedFileName: String {
        fileName ?? URL(string: url)?.lastPathComponent ?? name
    }

    func problems(in dataset: String) -> [String] {
        var problems: [String] = []
        let hex = /^[0-9a-f]{64}$/
        if (try? hex.wholeMatch(in: sha256)) == nil {
            problems.append("\(dataset) artifact '\(name)' needs a lowercase hexadecimal SHA-256")
        }
        if !url.hasPrefix("https://") {
            problems.append("\(dataset) artifact '\(name)' needs an https URL")
        }
        if !isPlainName(name) {
            problems.append("\(dataset) artifact '\(name)' needs a plain directory name")
        }
        // The stored name comes from the URL when `fileName` is absent, so check the name actually used.
        if !isPlainName(storedFileName) {
            problems.append("\(dataset) artifact '\(name)' stores '\(storedFileName)', which needs a plain file name")
        }
        return problems
    }
}

/// Whether `name` is a single path component that is neither hidden nor `.` or `..`.
func isPlainName(_ name: String) -> Bool {
    !name.isEmpty && !name.contains("/") && !name.contains("\\") && !name.hasPrefix(".")
}

/// A repository whose commits a dataset's cases name.
public struct DatasetRepository: Codable, Hashable, Sendable {
    /// The clone's directory name, and the name the dataset uses for the repository.
    public let name: String
    public let url: String
}
