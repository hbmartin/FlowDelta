import FlowDeltaCore
import FlowDeltaExport
import XCTest

final class StackScriptRendererTests: XCTestCase {
    /// The checks a script for `StackPlanFixture.alignedPlan()` makes before it creates anything, but for Graphite's.
    private let checks = #"""
    set -eu
    toplevel=$(git rev-parse --show-toplevel)
    cd "$toplevel"
    # Every path below is a file name, not a pattern.
    GIT_LITERAL_PATHSPECS=1
    export GIT_LITERAL_PATHSPECS

    base='base'
    target='target'
    if ! base_commit=$(git rev-parse --verify --quiet --end-of-options "$base^{commit}"); then
        echo "flowdelta stack: $base is not a commit." >&2
        exit 1
    fi
    if ! target_commit=$(git rev-parse --verify --quiet --end-of-options "$target^{commit}"); then
        echo "flowdelta stack: $target is not a commit." >&2
        exit 1
    fi
    if ! git diff --quiet || ! git diff --cached --quiet; then
        echo 'flowdelta stack: commit or stash your changes first.' >&2
        exit 1
    fi
    set -- \
        'Q.swift' \
        'C.swift' \
        'D.swift' \
        'New/D.swift'
    in_the_way=$(
        git ls-files --others --exclude-standard -- "$@"
        git ls-files --others --ignored --exclude-standard -- "$@"
    )
    if [ -n "$in_the_way" ]; then
        echo 'flowdelta stack: these untracked or ignored files are in the way; move them away first:' >&2
        printf '%s\n' "$in_the_way" >&2
        exit 1
    fi
    existing=''
    for branch in \
        'stack/1-formatting-and-cosmetic-changes' \
        'stack/2-late'
    do
        if git show-ref --verify --quiet "refs/heads/$branch"; then
            existing="$existing $branch"
        fi
    done
    if [ -n "$existing" ]; then
        echo "flowdelta stack: these branches already exist:$existing. Delete them or choose another prefix." >&2
        exit 1
    fi

    """#

    /// The failure report every script installs once its checks pass.
    private let trap = #"""
    original=$(git symbolic-ref -q --short HEAD || git rev-parse HEAD)
    created=''
    report_failure() {
        status=$?
        if [ "$status" -ne 0 ] && [ -n "$created" ]; then
            quoted=$(printf '%s\n' "$original" | sed "s/'/'\\\\''/g")
            echo "flowdelta stack: stopped after creating:$created." >&2
            echo "To start over: git reset -q --hard && git checkout -q '$quoted' && git branch -q -D$created" >&2
        fi
    }
    trap report_failure EXIT

    """#

    func testGitScriptCommitsEachSliceOnTheBranchBeforeIt() throws {
        let value = try FlowStackScriptRenderer().render(StackPlanFixture.alignedPlan())

        XCTAssertEqual(value, #"""
        #!/bin/sh
        # Created by FlowDelta: 2 stacked branches from base to target.
        # Each branch takes its slice's files from the target and commits them on the branch before it.
        # The script stops at the first error and never pushes. Before it creates anything, it refuses to run over
        # uncommitted changes, untracked or ignored files at the paths it writes, and branches that already exist.
        \#(checks)
        \#(trap)
        # 1/2 [cosmetic] Formatting and cosmetic changes
        git checkout -q --no-overwrite-ignore -b 'stack/1-formatting-and-cosmetic-changes' "$base_commit"
        created="$created "'stack/1-formatting-and-cosmetic-changes'
        git checkout -q "$target_commit" -- 'Q.swift'
        git commit -q -m 'Formatting and cosmetic changes' -m 'FlowDelta stack slice 1 of 2 (cosmetic).'

        # 2/2 [behavioral] `late`
        git checkout -q -b 'stack/2-late'
        created="$created "'stack/2-late'
        git rm -q --ignore-unmatch -- 'C.swift'
        git rm -q --ignore-unmatch -- 'D.swift'
        git checkout -q "$target_commit" -- 'New/D.swift'
        git commit -q -m '`late`' -m 'FlowDelta stack slice 2 of 2 (behavioral).'

        echo 'flowdelta stack: created 2 branches. Review them, then push them yourself.'
        outside=$(git diff --no-renames --name-only "$target_commit" HEAD)
        if [ -n "$outside" ]; then
            echo 'flowdelta stack: warning: these files differ from the target but are not part of any slice,' \
                'so the top branch does not match the target; commit them yourself:' >&2
            printf '%s\n' "$outside" >&2
        fi

        """#)
        XCTAssertFalse(value.contains("git push"))
    }

    func testGraphiteScriptCreatesEachBranchWithGtFromABranchAtTheBase() throws {
        let options = FlowStackScriptOptions(
            flavor: .graphite,
            branchPrefix: "me/topic",
            baseRevision: "main",
            targetRevision: "feature"
        )

        let value = try FlowStackScriptRenderer().render(StackPlanFixture.alignedPlan(), options: options)

        XCTAssertTrue(value.contains("base='main'\ntarget='feature'\n"))
        XCTAssertTrue(value.contains(#"""
            exit 1
        fi
        if ! git symbolic-ref -q HEAD >/dev/null; then
            echo 'flowdelta stack: HEAD is detached. Graphite stacks on the current branch, so check out a branch' \
                'at the base first, and run gt track on it if Graphite does not track it yet.' >&2
            exit 1
        fi
        if [ "$(git rev-parse HEAD)" != "$base_commit" ]; then
            echo "flowdelta stack: check out a branch at $base first; Graphite stacks on the current branch." >&2
            exit 1
        fi

        \#(trap)
        # 1/2 [cosmetic] Formatting and cosmetic changes
        git checkout -q "$target_commit" -- 'Q.swift'
        gt create 'me/topic/1-formatting-and-cosmetic-changes' -m 'Formatting and cosmetic changes'
        created="$created "'me/topic/1-formatting-and-cosmetic-changes'

        """#))
        XCTAssertTrue(value.contains("gt create 'me/topic/2-late' -m '`late`'\n"))
        XCTAssertFalse(value.contains("git commit"))
        XCTAssertFalse(value.contains("gt submit"))
        XCTAssertFalse(value.contains("git push"))
        XCTAssertFalse(value.contains("checkout -q -b"))
    }

    func testBlankTitlesFallBackToTheSliceNumber() throws {
        let plan = StackPlanFixture.plan([
            StackPlanFixture.Slice(name: "one", title: "Named"),
            StackPlanFixture.Slice(name: "two", title: " \n\t ")
        ])

        let git = try FlowStackScriptRenderer().render(plan)
        let graphite = try FlowStackScriptRenderer().render(plan, options: FlowStackScriptOptions(flavor: .graphite))

        XCTAssertTrue(git.contains("# 2/2 [behavioral] FlowDelta stack slice 2\n"))
        XCTAssertTrue(git.contains(
            "git commit -q --allow-empty -m 'FlowDelta stack slice 2' -m 'FlowDelta stack slice 2 of 2 (behavioral).'\n"
        ))
        XCTAssertTrue(graphite.contains("gt create 'stack/2-slice' -m 'FlowDelta stack slice 2'\n"))
        XCTAssertTrue(git.contains("-m 'Named' -m"))
    }

    func testPlanWithoutFilesSkipsTheUntrackedFileCheck() throws {
        let value = try FlowStackScriptRenderer().render(
            StackPlanFixture.plan([StackPlanFixture.Slice(name: "lonely", title: "Lonely")])
        )

        XCTAssertFalse(value.contains("ls-files"))
        XCTAssertFalse(value.contains("set --"))
        XCTAssertTrue(value.contains("for branch in \\\n    'stack/1-lonely'\ndo\n"))
    }

    func testScriptQuotesPathsMessagesAndRevisions() throws {
        let plan = StackPlanFixture.alignedPlan(
            paths: ("Dir With Space/it's.swift", "$(rm -rf).swift"),
            lateTitle: "Don't `run` $(this)\nor that"
        )

        let value = try FlowStackScriptRenderer().render(
            plan,
            options: FlowStackScriptOptions(baseRevision: "it's", targetRevision: "v1.0^{commit}")
        )

        XCTAssertTrue(value.contains("base='it'\\''s'\ntarget='v1.0^{commit}'\n"))
        XCTAssertTrue(value.contains("git checkout -q \"$target_commit\" -- 'Dir With Space/it'\\''s.swift'\n"))
        XCTAssertTrue(value.contains("git rm -q --ignore-unmatch -- '$(rm -rf).swift'\n"))
        XCTAssertTrue(value.contains("# 2/2 [behavioral] Don't `run` $(this) or that\n"))
        XCTAssertTrue(value.contains("git checkout -q -b 'stack/2-don-t-run-this-or-that'\n"))
        XCTAssertTrue(value.contains("git commit -q -m 'Don'\\''t `run` $(this) or that' -m"))
    }

    func testScriptRefusesPlansThatAreNotFileAligned() {
        XCTAssertThrowsError(try FlowStackScriptRenderer().render(StackPlanFixture.mixedPlan())) { error in
            XCTAssertEqual(error as? FlowStackScriptError, .notFileAligned(sharedFiles: ["A.swift"]))
            XCTAssertEqual(
                "\(error)",
                "The plan is not file-aligned: more than one slice changes A.swift. "
                    + "Merge or move concerns until each file has one slice, or stage the shared files by hand."
            )
        }
    }

    func testScriptRejectsEmptyPlansPseudoRevisionsAndBadPrefixes() {
        let renderer = FlowStackScriptRenderer()
        let plan = StackPlanFixture.alignedPlan()
        XCTAssertThrowsError(try renderer.render(StackPlanFixture.plan([]))) {
            XCTAssertEqual($0 as? FlowStackScriptError, .emptyPlan)
        }
        for revision in [RevisionIdentity.workingTree.value, RevisionIdentity.index.value, "", "-p", "a\nb"] {
            XCTAssertThrowsError(try renderer.render(plan, options: FlowStackScriptOptions(targetRevision: revision))) {
                XCTAssertEqual($0 as? FlowStackScriptError, .unsupportedRevision(revision))
            }
        }
        for prefix in ["", "-x", "a b", "a..b", "/a", "a/", "a//b", ".a", "a/.b", "a.lock", "a~1", "a:b", "a\\b"] {
            XCTAssertThrowsError(try renderer.render(plan, options: FlowStackScriptOptions(branchPrefix: prefix))) {
                XCTAssertEqual($0 as? FlowStackScriptError, .invalidBranchPrefix(prefix))
            }
        }
    }

    func testBranchNamesNumberSlicesInLandingOrderWithReadableSlugs() {
        let plan = StackPlanFixture.plan((1 ... 10).map { number in
            StackPlanFixture.Slice(
                name: "s\(number)",
                title: number == 1 ? "`ÉtéHandler.run` and 3 related changes" : "+++"
            )
        })

        let names = FlowStackScriptRenderer().branchNames(for: plan, prefix: "team/stack")

        XCTAssertEqual(names.first, "team/stack/01-t-handler-run-and-3-related-changes")
        XCTAssertEqual(names[1], "team/stack/02-slice")
        XCTAssertEqual(names.last, "team/stack/10-slice")
        XCTAssertEqual(
            FlowStackScriptRenderer().branchNames(
                for: StackPlanFixture.alignedPlan(),
                prefix: String(repeating: "x", count: 3)
            ),
            ["xxx/1-formatting-and-cosmetic-changes", "xxx/2-late"]
        )
    }

    /// A path is its bytes: a file renamed to the other spelling of its path, which differs only in how an accent is
    /// composed, gives up its old spelling, and so does a file renamed away from a path whose other spelling another
    /// slice adds. The check for untracked files names both spellings.
    func testARenameToTheOtherSpellingOfAPathRemovesTheOldSpelling() throws {
        let (decomposed, precomposed) = (PathSpellings.decomposed, PathSpellings.precomposed)
        let plan = StackPlanFixture.plan([
            StackPlanFixture.Slice(
                name: "respell",
                title: "Respell",
                files: [StackPlanFixture.file("\(precomposed).swift", "\(decomposed).swift", "respell")]
            ),
            StackPlanFixture.Slice(
                name: "move",
                title: "Move",
                files: [StackPlanFixture.file("\(precomposed)/a.go", "b.go", "move")]
            ),
            StackPlanFixture.Slice(
                name: "add",
                title: "Add",
                files: [StackPlanFixture.file(nil, "\(decomposed)/a.go", "add")]
            )
        ])

        let script = try PathSpellings.spelled(FlowStackScriptRenderer().render(plan))

        let operations = script.split(separator: "\n").filter {
            $0.hasPrefix("git rm ") || $0.hasPrefix("git checkout -q \"$target_commit\"")
        }
        XCTAssertEqual(operations, [
            #"git rm -q --ignore-unmatch -- 'caf\u{e9}.swift'"#,
            #"git checkout -q "$target_commit" -- 'cafe\u{301}.swift'"#,
            #"git rm -q --ignore-unmatch -- 'caf\u{e9}/a.go'"#,
            #"git checkout -q "$target_commit" -- 'b.go'"#,
            #"git checkout -q "$target_commit" -- 'cafe\u{301}/a.go'"#
        ])
        XCTAssertTrue(script.contains(#"""
        set -- \
            'caf\u{e9}.swift' \
            'cafe\u{301}.swift' \
            'caf\u{e9}/a.go' \
            'b.go' \
            'cafe\u{301}/a.go'
        in_the_way=$(
        """#), script)
    }

    func testSliceWithoutFilesCommitsAnEmptyCommit() throws {
        let plan = StackPlanFixture.plan([StackPlanFixture.Slice(name: "lonely", title: "Lonely")])

        let value = try FlowStackScriptRenderer().render(plan)

        XCTAssertTrue(value
            .contains("git commit -q --allow-empty -m 'Lonely' -m 'FlowDelta stack slice 1 of 1 (behavioral).'"))
    }
}
