import Foundation

/// One side of a revision comparison.
public enum RevisionEndpoint: Codable, Hashable, Sendable {
    /// A commit-ish such as `HEAD~2`, a branch, a tag or a commit ID.
    case commit(String)
    /// The best common ancestor of two commit-ishes.
    case mergeBase(String, String)
    /// The staged contents of the index.
    case index
    /// The files on disk, including untracked files that are not ignored.
    case workingTree
}

/// The reason a pair of endpoints cannot be compared.
public enum RevisionSpecError: Error, Equatable, Sendable, CustomStringConvertible {
    case unsupportedComparison(base: RevisionEndpoint, target: RevisionEndpoint)

    public var description: String {
        switch self {
        case let .unsupportedComparison(base, target):
            "Cannot compare \(Self.name(base)) with \(Self.name(target)): the base must be a commit, "
                + "or the index when the target is the working tree."
        }
    }

    private static func name(_ endpoint: RevisionEndpoint) -> String {
        switch endpoint {
        case let .commit(revision): "commit \(revision)"
        case let .mergeBase(first, second): "the merge base of \(first) and \(second)"
        case .index: "the index"
        case .workingTree: "the working tree"
        }
    }
}

/// The two endpoints of a revision comparison.
///
/// The base is never newer than the target in Git's sense, so these pairs are valid:
///
/// | Base | Target | Equivalent Git command |
/// | --- | --- | --- |
/// | commit or merge base | commit or merge base | `git diff A B` |
/// | commit or merge base | index | `git diff --cached A` (staged) |
/// | commit or merge base | working tree | `git diff A` plus untracked files |
/// | index | working tree | `git diff` (unstaged) |
///
/// Every other pair is rejected: the working tree is never a base, and an index base only compares with the working
/// tree.
public struct RevisionSpec: Codable, Hashable, Sendable {
    public let base: RevisionEndpoint
    public let target: RevisionEndpoint

    /// Creates a comparison, throwing `RevisionSpecError.unsupportedComparison` for a pair outside the valid matrix.
    public init(base: RevisionEndpoint, target: RevisionEndpoint) throws {
        guard Self.isValid(base: base, target: target) else {
            throw RevisionSpecError.unsupportedComparison(base: base, target: target)
        }
        self.base = base
        self.target = target
    }

    /// Decodes a comparison, reporting a pair outside the valid matrix as corrupted data at the working tree base, or
    /// otherwise at the target the base cannot be compared with.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let base = try container.decode(RevisionEndpoint.self, forKey: .base)
        let target = try container.decode(RevisionEndpoint.self, forKey: .target)
        guard Self.isValid(base: base, target: target) else {
            throw DecodingError.dataCorruptedError(
                forKey: base == .workingTree ? .base : .target,
                in: container,
                debugDescription: RevisionSpecError.unsupportedComparison(base: base, target: target).description
            )
        }
        self.init(validBase: base, target: target)
    }

    private init(validBase base: RevisionEndpoint, target: RevisionEndpoint) {
        self.base = base
        self.target = target
    }

    /// Compares two commit-ishes, as `git diff base target` does.
    public static func commits(_ base: String, _ target: String) -> RevisionSpec {
        RevisionSpec(validBase: .commit(base), target: .commit(target))
    }

    /// Parses Git's range notation.
    ///
    /// `A..B` compares `A` with `B`, and `A...B` compares the merge base of `A` and `B` with `B`, as `git diff` reads
    /// them. A missing side is `HEAD`, so `A..` compares `A` with `HEAD`. Returns `nil` for text that is not a range,
    /// that leaves both sides empty, or that contains a second range operator.
    public static func parseRange(_ text: String) -> RevisionSpec? {
        guard let operatorRange = text.range(of: "..") else { return nil }
        let base = String(text[..<operatorRange.lowerBound])
        var remainder = text[operatorRange.upperBound...]
        let symmetric = remainder.first == "."
        if symmetric {
            remainder = remainder.dropFirst()
        }
        let target = String(remainder)
        guard !base.isEmpty || !target.isEmpty,
              !target.hasPrefix("."),
              !target.contains("..")
        else { return nil }
        let resolvedBase = base.isEmpty ? "HEAD" : base
        let resolvedTarget = target.isEmpty ? "HEAD" : target
        guard symmetric else { return .commits(resolvedBase, resolvedTarget) }
        return RevisionSpec(validBase: .mergeBase(resolvedBase, resolvedTarget), target: .commit(resolvedTarget))
    }

    private static func isValid(base: RevisionEndpoint, target: RevisionEndpoint) -> Bool {
        switch base {
        case .commit, .mergeBase: true
        case .index: target == .workingTree
        case .workingTree: false
        }
    }

    private enum CodingKeys: String, CodingKey {
        case base
        case target
    }
}

public extension RevisionIdentity {
    /// The identity of snapshots read from the index.
    static let index = RevisionIdentity("INDEX")
    /// The identity of snapshots read from the working tree.
    static let workingTree = RevisionIdentity("WORKTREE")
}
