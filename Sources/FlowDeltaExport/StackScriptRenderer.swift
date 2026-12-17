import FlowDeltaCore

/// The tool a stack script creates branches with.
public enum FlowStackScriptFlavor: String, Codable, CaseIterable, Sendable {
    /// `git checkout -b` and `git commit`.
    case git
    /// Graphite's `gt create`, which stacks each branch on the current one.
    case graphite
}

/// How a stack script names its branches and which revisions it reads.
public struct FlowStackScriptOptions: Hashable, Sendable {
    public var flavor: FlowStackScriptFlavor
    /// Branches are named `<prefix>/<n>-<slug>`.
    public var branchPrefix: String
    /// The commit-ish the first branch starts from, or nil for the plan's base revision.
    public var baseRevision: String?
    /// The commit-ish each slice takes its files from, or nil for the plan's target revision.
    public var targetRevision: String?

    public init(
        flavor: FlowStackScriptFlavor = .git,
        branchPrefix: String = "stack",
        baseRevision: String? = nil,
        targetRevision: String? = nil
    ) {
        self.flavor = flavor
        self.branchPrefix = branchPrefix
        self.baseRevision = baseRevision
        self.targetRevision = targetRevision
    }
}

/// Why a stack plan cannot become a script.
public enum FlowStackScriptError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Two or more slices change these files, so no slice can take them whole.
    case notFileAligned(sharedFiles: [String])
    /// The plan has no slices.
    case emptyPlan
    /// The revision is not a commit-ish Git can check files out of, such as the index or the working tree.
    case unsupportedRevision(String)
    /// The prefix does not make valid branch names.
    case invalidBranchPrefix(String)

    public var description: String {
        switch self {
        case let .notFileAligned(files):
            "The plan is not file-aligned: more than one slice changes \(files.joined(separator: ", ")). "
                + "Merge or move concerns until each file has one slice, or stage the shared files by hand."
        case .emptyPlan:
            "The plan has no slices, so there is nothing to stack."
        case let .unsupportedRevision(revision):
            "\(revision.isEmpty ? "An empty revision" : revision) is not a commit that Git can check files out of. "
                + "Commit the changes first, then plan the stack against that commit."
        case let .invalidBranchPrefix(prefix):
            "\(prefix.isEmpty ? "An empty prefix" : prefix) does not make valid Git branch names."
        }
    }
}

/// Writes a POSIX `sh` script that creates one branch per slice of a file-aligned stack plan.
///
/// The script starts with `set -eu`, moves to the top of the work tree, and makes Git read every path literally.
/// Before it creates anything, it resolves both revisions to commits once, then refuses to run over uncommitted
/// changes, untracked or ignored files at the paths it writes or removes, or branches it would create (see
/// `StackScriptChecks`). Then, slice by slice in landing order, it takes each of the slice's files from the target
/// (`git checkout <target> -- <path>`, or `git rm` for a removed or renamed path) and commits them on a new branch
/// named `<prefix>/<n>-<slug>`, which starts from the base for the first slice and from the previous branch after
/// that. The Graphite flavor stages the same files and runs `gt create` instead, so it must start on a branch at the
/// base. If a command fails, the script lists the branches it created and how to delete them; at the end it warns
/// about changed files no slice holds. The script never pushes. Every path, message and revision is single-quoted.
public struct FlowStackScriptRenderer: Sendable {
    /// The longest slug a branch name takes from a slice title.
    static let maximumSlugLength = 50

    public init() {}

    public func render(
        _ plan: FlowStackPlan,
        options: FlowStackScriptOptions = FlowStackScriptOptions()
    ) throws(FlowStackScriptError) -> String {
        guard plan.isFileAligned, plan.sharedFiles.isEmpty else {
            throw .notFileAligned(sharedFiles: plan.sharedFiles.map(\.path))
        }
        guard !plan.slices.isEmpty else { throw .emptyPlan }
        let base = options.baseRevision ?? plan.base.value
        let target = options.targetRevision ?? plan.target.value
        for revision in [base, target] where !Self.isCheckoutRevision(revision) {
            throw .unsupportedRevision(revision)
        }
        guard Self.isValidBranchPrefix(options.branchPrefix) else {
            throw .invalidBranchPrefix(options.branchPrefix)
        }
        let names = branchNames(for: plan, prefix: options.branchPrefix)
        let count = plan.slices.count
        // A path that another file is renamed to is written by that file's checkout, so it is never removed. A path
        // is its bytes, so the other spelling of a path, with an accent composed the other way, is still removed.
        let newPaths = Set(plan.slices.flatMap(\.files).compactMap { $0.newPath.map(ExactPath.init) })
        let operations = plan.slices.map { Self.fileOperations(of: $0, keeping: newPaths) }
        var lines = Self.header(count: count, base: base, target: target)
        lines += StackScriptChecks.lines(
            base: base,
            target: target,
            paths: operations.flatMap { $0.map(\.path) },
            branches: names,
            flavor: options.flavor
        )
        lines += [""] + StackScriptChecks.failureReport + [""]
        for (index, slice) in plan.slices.enumerated() {
            lines += Self.commands(
                for: slice,
                number: index + 1,
                of: count,
                branch: names[index],
                flavor: options.flavor,
                files: operations[index]
            )
        }
        lines += StackScriptChecks.ending(count: count)
        return lines.joined(separator: "\n") + "\n"
    }

    /// The branch names a script for the plan creates, in landing order: `<prefix>/<n>-<slug>`, where `n` counts
    /// from 1 with as many digits as the number of slices, and the slug is the title's ASCII letters and digits in
    /// lowercase, joined by hyphens.
    public func branchNames(for plan: FlowStackPlan, prefix: String = "stack") -> [String] {
        let width = String(plan.slices.count).count
        return plan.slices.enumerated().map { index, slice in
            let number = String(index + 1)
            let padded = String(repeating: "0", count: max(0, width - number.count)) + number
            return "\(prefix)/\(padded)-\(Self.slug(slice.title))"
        }
    }

    /// The paths a slice removes with `git rm` and checks out from the target, in the order the script runs them.
    ///
    /// A renamed file's old path is removed unless some file of the plan is renamed or added to it. Paths compare by
    /// their bytes, as Git compares them, so a rename that only composes an accent the other way removes the old
    /// spelling.
    private static func fileOperations(
        of slice: FlowStackSlice,
        keeping newPaths: Set<ExactPath>
    ) -> [StackFileOperation] {
        slice.files.flatMap { file -> [StackFileOperation] in
            var operations: [StackFileOperation] = []
            if let oldPath = file.oldPath, !newPaths.contains(ExactPath(oldPath)) {
                operations.append(StackFileOperation(path: oldPath, removes: true))
            }
            if let newPath = file.newPath {
                operations.append(StackFileOperation(path: newPath, removes: false))
            }
            return operations
        }
    }

    private static func commands(
        for slice: FlowStackSlice,
        number: Int,
        of count: Int,
        branch: String,
        flavor: FlowStackScriptFlavor,
        files: [StackFileOperation]
    ) -> [String] {
        let title = commitTitle(slice.title, number: number)
        var lines = ["# \(number)/\(count) [\(slice.label)] \(title)"]
        if flavor == .git {
            let protection = number == 1 ? " --no-overwrite-ignore" : ""
            lines.append(
                "git checkout -q\(protection) -b \(ShellQuote.quote(branch))"
                    + (number == 1 ? " \"$base_commit\"" : "")
            )
            lines.append(StackScriptChecks.record(branch))
        }
        lines += files.map { file in
            file.removes
                ? "git rm -q --ignore-unmatch -- \(ShellQuote.quote(file.path))"
                : "git checkout -q \"$target_commit\" -- \(ShellQuote.quote(file.path))"
        }
        switch flavor {
        case .git:
            let empty = slice.files.isEmpty ? " --allow-empty" : ""
            let body = "FlowDelta stack slice \(number) of \(count) (\(slice.label))."
            lines.append("git commit -q\(empty) -m \(ShellQuote.quote(title)) -m \(ShellQuote.quote(body))")
        case .graphite:
            lines.append("gt create \(ShellQuote.quote(branch)) -m \(ShellQuote.quote(title))")
            lines.append(StackScriptChecks.record(branch))
        }
        lines.append("")
        return lines
    }

    private static func header(count: Int, base: String, target: String) -> [String] {
        let branches = "\(count) stacked branch\(count == 1 ? "" : "es")"
        return [
            "#!/bin/sh",
            "# Created by FlowDelta: \(branches) from \(singleLine(base)) to \(singleLine(target)).",
            "# Each branch takes its slice's files from the target and commits them on the branch before it.",
            "# The script stops at the first error and never pushes. Before it creates anything, it refuses to run "
                + "over",
            "# uncommitted changes, untracked or ignored files at the paths it writes, and branches that already "
                + "exist."
        ]
    }

    /// The slice's title on one line, or `FlowDelta stack slice <n>` when it has nothing but whitespace, which would
    /// make Git refuse the commit message.
    private static func commitTitle(_ title: String, number: Int) -> String {
        let line = singleLine(title)
        return line.allSatisfy(\.isWhitespace) ? "FlowDelta stack slice \(number)" : line
    }

    static func slug(_ title: String) -> String {
        var slug = ""
        for scalar in title.lowercased().unicodeScalars {
            if isASCIIAlphanumeric(scalar) {
                slug.unicodeScalars.append(scalar)
            } else if !slug.isEmpty, !slug.hasSuffix("-") {
                slug.append("-")
            }
        }
        slug = String(slug.prefix(maximumSlugLength))
        while slug.hasSuffix("-") {
            slug.removeLast()
        }
        return slug.isEmpty ? "slice" : slug
    }

    private static func isASCIIAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        ("a" ... "z").contains(scalar) || ("A" ... "Z").contains(scalar) || ("0" ... "9").contains(scalar)
    }

    private static func singleLine(_ text: String) -> String {
        String(text.map { $0.isNewline ? " " : $0 })
    }

    /// A revision Git can check files out of: not empty, not an option, on one line, and not the index or the
    /// working tree.
    private static func isCheckoutRevision(_ revision: String) -> Bool {
        !revision.isEmpty && !revision.hasPrefix("-") && !revision.contains(where: \.isNewline)
            && !revision.unicodeScalars.contains { $0.value == 0 }
            && revision != RevisionIdentity.index.value && revision != RevisionIdentity.workingTree.value
    }

    /// Whether `prefix` makes valid Git branch names, as `render` requires: ASCII letters, digits, `-`, `_`, `.` and
    /// `/`, not starting with `-` and without `..`, in `/`-separated components that are not empty, do not start
    /// with `.` and do not end with `.lock`.
    public static func isValidBranchPrefix(_ prefix: String) -> Bool {
        let allowed = prefix.unicodeScalars.allSatisfy { isASCIIAlphanumeric($0) || "-_./".unicodeScalars.contains($0) }
        guard allowed, !prefix.isEmpty, !prefix.hasPrefix("-"), !prefix.contains("..") else { return false }
        return prefix.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { component in
            !component.isEmpty && !component.hasPrefix(".") && !component.hasSuffix(".lock")
        }
    }
}

/// POSIX shell quoting.
enum ShellQuote {
    /// The text in single quotes, with each embedded `'` written as `'\''`.
    static func quote(_ text: String) -> String {
        "'" + text.split(separator: "'", omittingEmptySubsequences: false).joined(separator: "'\\''") + "'"
    }
}

/// A file command in a stack script: remove the path with `git rm`, or check it out from the target.
struct StackFileOperation: Hashable {
    let path: String
    let removes: Bool
}
