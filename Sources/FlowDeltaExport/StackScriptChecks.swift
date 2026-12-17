import FlowDeltaCore

/// The parts of a stack script around its slices.
///
/// Before the script creates anything, it moves to the top of the work tree, makes Git read every path literally,
/// resolves both revisions to commits once, and refuses to run over uncommitted changes, untracked or ignored files
/// at the paths it writes or removes, or branches it would create. Once it starts creating branches, an `EXIT` trap
/// lists them if a later command fails, with the commands that undo them. At the end it warns about files that differ
/// from the target but are in no slice.
enum StackScriptChecks {
    /// The checks before the first branch, ending with Graphite's when the script uses `gt`.
    ///
    /// The script stores the resolved commits in `base_commit` and `target_commit`, so a symbolic revision such as
    /// `HEAD` keeps naming the same commit after the script moves `HEAD`.
    static func lines(
        base: String,
        target: String,
        paths: [String],
        branches: [String],
        flavor: FlowStackScriptFlavor
    ) -> [String] {
        var lines = [
            "set -eu",
            "toplevel=$(git rev-parse --show-toplevel)",
            "cd \"$toplevel\"",
            "# Every path below is a file name, not a pattern.",
            "GIT_LITERAL_PATHSPECS=1",
            "export GIT_LITERAL_PATHSPECS",
            "",
            "base=\(ShellQuote.quote(base))",
            "target=\(ShellQuote.quote(target))"
        ]
        lines += resolution(of: "base") + resolution(of: "target")
        lines += [
            "if ! git diff --quiet || ! git diff --cached --quiet; then",
            "    echo 'flowdelta stack: commit or stash your changes first.' >&2",
            "    exit 1",
            "fi"
        ]
        // Each path once, by its bytes, so both spellings of a path whose accent is composed two ways are checked.
        var seen = Set<ExactPath>()
        lines += untrackedFileCheck(paths.filter { seen.insert(ExactPath($0)).inserted })
        lines += existingBranchCheck(branches)
        if flavor == .graphite {
            lines += graphiteChecks
        }
        return lines
    }

    /// Records the branches the script creates and, when it fails after creating one, lists them with the commands
    /// that discard its partial work, return to the branch it started on, and delete them.
    static let failureReport = [
        "original=$(git symbolic-ref -q --short HEAD || git rev-parse HEAD)",
        "created=''",
        "report_failure() {",
        "    status=$?",
        "    if [ \"$status\" -ne 0 ] && [ -n \"$created\" ]; then",
        #"        quoted=$(printf '%s\n' "$original" | sed "s/'/'\\\\''/g")"#,
        "        echo \"flowdelta stack: stopped after creating:$created.\" >&2",
        "        echo \"To start over: git reset -q --hard && git checkout -q '$quoted' && "
            + "git branch -q -D$created\" >&2",
        "    fi",
        "}",
        "trap report_failure EXIT"
    ]

    /// The line that adds a branch to the ones the failure report lists.
    static func record(_ branch: String) -> String {
        "created=\"$created \"\(ShellQuote.quote(branch))"
    }

    /// The closing message, then a warning listing the files where the top branch still differs from the target.
    ///
    /// A plan only holds the source files FlowDelta analyzed, so other changes, such as documentation, mode changes
    /// or files in other languages, are in no slice. The script still exits 0 then: every branch exists and holds its
    /// slice, which is the stack the plan describes, and a failure status would run the failure report and advise
    /// deleting a usable stack. The warning names the files to commit on top.
    static func ending(count: Int) -> [String] {
        [
            "echo 'flowdelta stack: created \(count) branch\(count == 1 ? "" : "es"). "
                + "Review them, then push them yourself.'",
            "outside=$(git diff --no-renames --name-only \"$target_commit\" HEAD)",
            "if [ -n \"$outside\" ]; then",
            "    echo 'flowdelta stack: warning: these files differ from the target but are not part of any slice,' \\",
            "        'so the top branch does not match the target; commit them yourself:' >&2",
            #"    printf '%s\n' "$outside" >&2"#,
            "fi"
        ]
    }

    private static func resolution(of name: String) -> [String] {
        [
            "if ! \(name)_commit=$(git rev-parse --verify --quiet --end-of-options \"$\(name)^{commit}\"); then",
            "    echo \"flowdelta stack: $\(name) is not a commit.\" >&2",
            "    exit 1",
            "fi"
        ]
    }

    /// Refuses untracked files, ignored or not, at the paths the script writes or removes, which `git checkout` would
    /// overwrite without asking. A plan without files has no such paths, and `git ls-files` without paths would list
    /// every untracked file, so the check is left out.
    private static func untrackedFileCheck(_ paths: [String]) -> [String] {
        guard !paths.isEmpty else { return [] }
        return ["set -- \\"] + continued(paths) + [
            "in_the_way=$(",
            "    git ls-files --others --exclude-standard -- \"$@\"",
            "    git ls-files --others --ignored --exclude-standard -- \"$@\"",
            ")",
            "if [ -n \"$in_the_way\" ]; then",
            "    echo 'flowdelta stack: these untracked or ignored files are in the way; move them away first:' >&2",
            #"    printf '%s\n' "$in_the_way" >&2"#,
            "    exit 1",
            "fi"
        ]
    }

    private static func existingBranchCheck(_ branches: [String]) -> [String] {
        ["existing=''", "for branch in \\"] + continued(branches) + [
            "do",
            "    if git show-ref --verify --quiet \"refs/heads/$branch\"; then",
            "        existing=\"$existing $branch\"",
            "    fi",
            "done",
            "if [ -n \"$existing\" ]; then",
            "    echo \"flowdelta stack: these branches already exist:$existing. "
                + "Delete them or choose another prefix.\" >&2",
            "    exit 1",
            "fi"
        ]
    }

    /// `gt create` stacks each branch on the current one, so the script must start on a branch, not a detached
    /// `HEAD`, and that branch must be at the base.
    private static let graphiteChecks = [
        "if ! git symbolic-ref -q HEAD >/dev/null; then",
        "    echo 'flowdelta stack: HEAD is detached. Graphite stacks on the current branch, so check out a branch' \\",
        "        'at the base first, and run gt track on it if Graphite does not track it yet.' >&2",
        "    exit 1",
        "fi",
        "if [ \"$(git rev-parse HEAD)\" != \"$base_commit\" ]; then",
        "    echo \"flowdelta stack: check out a branch at $base first; Graphite stacks on the current branch.\" >&2",
        "    exit 1",
        "fi"
    ]

    /// Each word quoted on its own indented line, with a line continuation after all but the last.
    private static func continued(_ words: [String]) -> [String] {
        words.enumerated().map { index, word in
            "    \(ShellQuote.quote(word))" + (index == words.count - 1 ? "" : " \\")
        }
    }
}
