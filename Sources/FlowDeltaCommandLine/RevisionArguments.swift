@preconcurrency import ArgumentParser
import FlowDeltaCore

/// The revisions a command compares: a base and an optional target, a range, or one of the working state flags.
///
/// | Arguments | Compares |
/// | --- | --- |
/// | `A` | `A` with `HEAD` |
/// | `A B` or `A..B` | `A` with `B` (a missing side of a range is `HEAD`) |
/// | `A...B` | the merge base of `A` and `B` with `B` |
/// | `--staged [A]` | `A` (default `HEAD`) with the index |
/// | `--unstaged` | the index with the working tree |
/// | `--worktree [A]` | `A` (default `HEAD`) with the working tree |
struct RevisionArguments: ParsableArguments {
    @Flag(help: "Compare with the index or the working tree instead of a target commit.")
    var workingState: WorkingState?

    @Argument(help: "Base commit-ish, or a range: A..B compares A with B, A...B compares their merge base with B.")
    var base: String?

    @Argument(help: "Target commit-ish (default: HEAD).")
    var target: String?

    /// Whether no revision or working state flag was given.
    var isEmpty: Bool {
        workingState == nil && base == nil && target == nil
    }

    /// The comparison the arguments name. Throws `ValidationError` for arguments that name none.
    func spec() throws -> RevisionSpec {
        if base?.isEmpty == true || target?.isEmpty == true {
            throw ValidationError("A revision cannot be empty.")
        }
        if let target, target.contains("..") {
            throw ValidationError("The target \(target) is a range. Give two revisions or one range.")
        }
        switch workingState {
        case nil:
            return try commitSpec()
        case .staged?:
            return try RevisionSpec(base: workingStateBase(for: .staged), target: .index)
        case .unstaged?:
            guard base == nil else {
                throw ValidationError("--unstaged compares the index with the working tree and takes no revisions.")
            }
            return try RevisionSpec(base: .index, target: .workingTree)
        case .worktree?:
            return try RevisionSpec(base: workingStateBase(for: .worktree), target: .workingTree)
        }
    }

    private func commitSpec() throws -> RevisionSpec {
        guard let base else {
            throw ValidationError(
                "Missing a base revision. Give a base and an optional target, a range such as A..B or A...B, "
                    + "or --staged, --unstaged or --worktree."
            )
        }
        guard base.contains("..") else {
            return .commits(base, target ?? "HEAD")
        }
        if let target {
            throw ValidationError("The range \(base) already names a target, so \(target) is extra.")
        }
        guard let spec = RevisionSpec.parseRange(base) else {
            throw ValidationError("\(base) is not a revision range. Use A..B, A...B, A.. or ..B.")
        }
        return spec
    }

    /// The base of a comparison with the index or the working tree: the one revision given, or `HEAD`.
    private func workingStateBase(for state: WorkingState) throws -> RevisionEndpoint {
        guard target == nil else {
            throw ValidationError("--\(state.rawValue) takes at most one base revision.")
        }
        guard let base else { return .commit("HEAD") }
        guard !base.contains("..") else {
            throw ValidationError("--\(state.rawValue) takes a base revision, not the range \(base).")
        }
        return .commit(base)
    }
}

/// The working state a comparison's target reads instead of a commit.
enum WorkingState: String, EnumerableFlag {
    case staged
    case unstaged
    case worktree

    static func help(for value: WorkingState) -> ArgumentHelp? {
        switch value {
        case .staged:
            "Compare the base (default: HEAD) with the staged index."
        case .unstaged:
            "Compare the index with the working tree."
        case .worktree:
            "Compare the base (default: HEAD) with the working tree, including untracked files."
        }
    }
}
