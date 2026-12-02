import FlowDeltaCore
import FlowDeltaExport
import XCTest

final class StackScriptRendererTests: XCTestCase {
    private let preamble = """
    set -eu

    base='base'
    target='target'

    if ! git diff --quiet || ! git diff --cached --quiet; then
        echo 'flowdelta stack: commit or stash your changes first.' >&2
        exit 1
    fi
    for revision in "$base" "$target"; do
        if ! git rev-parse --verify --quiet "$revision^{commit}" >/dev/null; then
            echo "flowdelta stack: $revision is not a commit." >&2
            exit 1
        fi
    done

    """

    func testGitScriptCommitsEachSliceOnTheBranchBeforeIt() throws {
        let value = try FlowStackScriptRenderer().render(StackPlanFixture.alignedPlan())

        XCTAssertEqual(value, """
        #!/bin/sh
        # Created by FlowDelta: 2 stacked branches from base to target.
        # Each branch takes its slice's files from the target and commits them on the branch before it.
        # The script stops at the first error, refuses uncommitted changes and never pushes.
        \(preamble)
        # 1/2 [cosmetic] Formatting and cosmetic changes
        git checkout -q -b 'stack/1-formatting-and-cosmetic-changes' "$base"
        git checkout -q "$target" -- 'Q.swift'
        git commit -q -m 'Formatting and cosmetic changes' -m 'FlowDelta stack slice 1 of 2 (cosmetic).'

        # 2/2 [behavioral] `late`
        git checkout -q -b 'stack/2-late'
        git rm -q --ignore-unmatch -- 'C.swift'
        git rm -q --ignore-unmatch -- 'D.swift'
        git checkout -q "$target" -- 'New/D.swift'
        git commit -q -m '`late`' -m 'FlowDelta stack slice 2 of 2 (behavioral).'

        echo 'flowdelta stack: created 2 branches. Review them, then push them yourself.'

        """)
        XCTAssertFalse(value.contains("git push"))
    }

    func testGraphiteScriptCreatesEachBranchWithGtFromTheBase() throws {
        let options = FlowStackScriptOptions(
            flavor: .graphite,
            branchPrefix: "me/topic",
            baseRevision: "main",
            targetRevision: "feature"
        )

        let value = try FlowStackScriptRenderer().render(StackPlanFixture.alignedPlan(), options: options)

        XCTAssertTrue(value.contains("base='main'\ntarget='feature'\n"))
        XCTAssertTrue(value.contains("""
        if [ "$(git rev-parse HEAD)" != "$(git rev-parse "$base^{commit}")" ]; then
            echo "flowdelta stack: check out a branch at $base first; Graphite stacks on the current branch." >&2
            exit 1
        fi

        # 1/2 [cosmetic] Formatting and cosmetic changes
        git checkout -q "$target" -- 'Q.swift'
        gt create 'me/topic/1-formatting-and-cosmetic-changes' -m 'Formatting and cosmetic changes'

        """))
        XCTAssertTrue(value.contains("gt create 'me/topic/2-late' -m '`late`'\n"))
        XCTAssertFalse(value.contains("git commit"))
        XCTAssertFalse(value.contains("gt submit"))
        XCTAssertFalse(value.contains("git push"))
        XCTAssertFalse(value.contains("checkout -q -b"))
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
        XCTAssertTrue(value.contains("git checkout -q \"$target\" -- 'Dir With Space/it'\\''s.swift'\n"))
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

    func testSliceWithoutFilesCommitsAnEmptyCommit() throws {
        let plan = StackPlanFixture.plan([StackPlanFixture.Slice(name: "lonely", title: "Lonely")])

        let value = try FlowStackScriptRenderer().render(plan)

        XCTAssertTrue(value
            .contains("git commit -q --allow-empty -m 'Lonely' -m 'FlowDelta stack slice 1 of 1 (behavioral).'"))
    }
}
