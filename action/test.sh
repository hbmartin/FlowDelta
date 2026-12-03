#!/bin/bash

# Tests the FlowDelta action's scripts locally, without GitHub: install.sh against a fake release served by a fake
# `gh`, analyze.sh against a scratch repository with a real flowdelta, comment.sh against a fake `gh api`, and
# finish.sh. Run it with the bash the action may get (macOS: /bin/bash 3.2).
#
# Usage: action/test.sh [path/to/flowdelta]   (default: .build/debug/flowdelta, built if missing)

set -euo pipefail

action=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$action")
binary=${1:-$root/.build/debug/flowdelta}
if [[ ! -x $binary ]]; then
    swift build --package-path "$root" --product flowdelta >&2
fi
binary=$(cd "$(dirname "$binary")" && pwd)/$(basename "$binary")

scratch=$(mktemp -d "${TMPDIR:-/tmp}/flowdelta-action-test.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
failures=0

check() {
    local description=$1
    shift
    if "$@"; then
        echo "ok    $description"
    else
        echo "FAIL  $description"
        failures=$((failures + 1))
    fi
}

# Succeeds when the command fails.
fails() {
    if "$@"; then
        return 1
    fi
    return 0
}

# Runs the command without its standard error.
quietly() {
    "$@" 2>/dev/null
}

# Succeeds when the command exits with status $1.
exits() {
    local expected=$1 status=0
    shift
    "$@" 2>/dev/null || status=$?
    [[ $status == "$expected" ]]
}

# The value of output $2 in GITHUB_OUTPUT file $1.
output_value() {
    sed -n "s/^$2=//p" "$1" | tail -n 1
}

# A fresh runner environment in $scratch/$1: RUNNER_TEMP, GITHUB_OUTPUT and GITHUB_PATH.
runner() {
    local name=$1
    rm -rf "${scratch:?}/$name"
    mkdir -p "$scratch/$name/temp"
    : > "$scratch/$name/output"
    : > "$scratch/$name/path"
    export RUNNER_TEMP="$scratch/$name/temp" GITHUB_OUTPUT="$scratch/$name/output" GITHUB_PATH="$scratch/$name/path"
}

git_in() {
    local directory=$1
    shift
    git -C "$directory" -c user.name=FlowDelta -c user.email=test@example.com -c commit.gpgsign=false \
        -c core.hooksPath=/dev/null "$@"
}

# A fake `gh` on PATH. `release download` copies from $FAKE_RELEASE; `api` logs its arguments to $FAKE_GH_LOG and
# answers by $FAKE_GH_MODE: existing (one marked comment), none, forbidden (HTTP 403) or broken (HTTP 500).
mkdir -p "$scratch/bin"
cat > "$scratch/bin/gh" <<'FAKE'
#!/bin/bash
set -euo pipefail
echo "$*" >> "$FAKE_GH_LOG"
if [[ $1 == release && $2 == download ]]; then
    shift 2
    directory=
    patterns=()
    while (( $# > 0 )); do
        case "$1" in
            --dir) directory=$2; shift 2 ;;
            --pattern) patterns+=("$2"); shift 2 ;;
            --repo) shift 2 ;;
            *) shift ;;
        esac
    done
    for pattern in "${patterns[@]}"; do cp "$FAKE_RELEASE/$pattern" "$directory/"; done
    exit 0
fi
case "$FAKE_GH_MODE" in
    forbidden) echo "gh: Resource not accessible by integration (HTTP 403)" >&2; exit 1 ;;
    broken) echo "gh: Server Error (HTTP 500)" >&2; exit 1 ;;
esac
if [[ " $* " == *" --paginate "* ]]; then
    [[ $FAKE_GH_MODE == existing ]] && echo 4242
fi
exit 0
FAKE
chmod +x "$scratch/bin/gh"
export PATH="$scratch/bin:$PATH" FAKE_GH_LOG="$scratch/gh.log" GH_TOKEN=test-token

# --- install.sh ---------------------------------------------------------------------------------------------------

case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) asset=flowdelta-linux-x86_64.tar.gz ;;
    Linux-aarch64 | Linux-arm64) asset=flowdelta-linux-aarch64.tar.gz ;;
    Darwin-arm64) asset=flowdelta-macos-arm64.tar.gz ;;
    *) asset= ;;
esac
if [[ -n $asset ]]; then
    export FAKE_RELEASE="$scratch/release"
    mkdir -p "$FAKE_RELEASE/content"
    printf '#!/bin/bash\necho 0.4.0\n' > "$FAKE_RELEASE/content/flowdelta"
    chmod +x "$FAKE_RELEASE/content/flowdelta"
    tar -czf "$FAKE_RELEASE/$asset" -C "$FAKE_RELEASE/content" flowdelta
    if command -v sha256sum >/dev/null 2>&1; then
        (cd "$FAKE_RELEASE" && sha256sum "$asset" > SHA256SUMS)
    else
        (cd "$FAKE_RELEASE" && shasum -a 256 "$asset" > SHA256SUMS)
    fi

    runner install
    : > "$FAKE_GH_LOG"
    check "install.sh installs the release the action's tag names" env FLOWDELTA_VERSION= FLOWDELTA_ACTION_REF=v0.4.0 \
        FLOWDELTA_ACTION_REPOSITORY=owner/flowdelta FLOWDELTA_BUILD_FROM_SOURCE=false GITHUB_ACTION_PATH="$root" \
        "$action/install.sh"
    installed=$(output_value "$GITHUB_OUTPUT" binary)
    check "install.sh reports the binary" test "$installed" = "$RUNNER_TEMP/flowdelta-release/bin/flowdelta"
    check "install.sh adds it to PATH" grep -qx "$RUNNER_TEMP/flowdelta-release/bin" "$GITHUB_PATH"
    check "install.sh downloads the tag from the action's repository" \
        grep -q -- "release download v0.4.0 --repo owner/flowdelta" "$FAKE_GH_LOG"

    runner latest
    : > "$FAKE_GH_LOG"
    check "install.sh takes latest for an action used at a branch" env FLOWDELTA_ACTION_REF=main \
        FLOWDELTA_REPOSITORY=owner/flowdelta "$action/install.sh"
    check "install.sh asks gh for the latest release" grep -q -- "release download --repo owner/flowdelta" "$FAKE_GH_LOG"

    runner mismatch
    check "install.sh refuses a version the binary does not report" \
        fails quietly env FLOWDELTA_VERSION=0.4.1 FLOWDELTA_REPOSITORY=owner/flowdelta "$action/install.sh"

    runner tampered
    printf 'tampered' >> "$FAKE_RELEASE/$asset"
    check "install.sh refuses an asset that does not match SHA256SUMS" \
        fails quietly env FLOWDELTA_VERSION=0.4.0 FLOWDELTA_REPOSITORY=owner/flowdelta "$action/install.sh"

    runner version
    check "install.sh refuses a version that is not a release" \
        fails quietly env FLOWDELTA_VERSION="../../x" FLOWDELTA_REPOSITORY=owner/flowdelta "$action/install.sh"
fi

# --- analyze.sh ---------------------------------------------------------------------------------------------------

repository="$scratch/repository"
mkdir -p "$repository"
git_in "$repository" init -q --template=
printf 'func value(_ x: Int) -> Int {\n    if x > 0 {\n        return 1\n    }\n    return 0\n}\n' > "$repository/Value.swift"
git_in "$repository" add -A
git_in "$repository" commit -qm base
base=$(git_in "$repository" rev-parse HEAD)
printf 'func value(_ x: Int) -> Int {\n    if x > 1 {\n        return 1\n    }\n    return 0\n}\n' > "$repository/Value.swift"
git_in "$repository" add -A
git_in "$repository" commit -qm target
head=$(git_in "$repository" rev-parse HEAD)

analyze() {
    env FLOWDELTA_BINARY="$binary" FLOWDELTA_WORKING_DIRECTORY="$repository" "$@" "$action/analyze.sh" > "$scratch/analyze.log" 2>&1
}

runner table
check "analyze.sh writes the table and comment for a pull request" analyze FLOWDELTA_EVENT_NAME=pull_request \
    FLOWDELTA_PULL_REQUEST_BASE="$base" FLOWDELTA_PULL_REQUEST_HEAD="$head" FLOWDELTA_FORMATS=table
check "analyze.sh records exit code 0" test "$(output_value "$GITHUB_OUTPUT" exit-code)" = 0
check "analyze.sh compares from the merge base" grep -q -- "-- $base...$head" "$scratch/analyze.log"
check "analyze.sh writes the table" grep -q MODIFIED "$(output_value "$GITHUB_OUTPUT" table-file)"
check "analyze.sh prints the table" grep -q MODIFIED "$scratch/analyze.log"
check "analyze.sh writes the comment" grep -q '<!-- flowdelta:pr-comment -->' "$(output_value "$GITHUB_OUTPUT" comment-file)"
check "analyze.sh lists no SARIF it did not write" test -z "$(output_value "$GITHUB_OUTPUT" sarif-file)"
check "analyze.sh reports the repository root" test "$(output_value "$GITHUB_OUTPUT" repository-root)" = \
    "$(git_in "$repository" rev-parse --show-toplevel)"

runner formats
check "analyze.sh writes every format in one run" analyze FLOWDELTA_BASE="$base" FLOWDELTA_HEAD="$head" \
    FLOWDELTA_FORMATS="json, sarif mermaid,markdown ranges codeql-ranges pr-comment table json"
check "analyze.sh runs flowdelta once with one --emit per format" test "$(grep -o -- '--emit' "$scratch/analyze.log" | wc -l | tr -d ' ')" = 7
for name in flowdelta.json flowdelta.sarif flowdelta.mmd flowdelta.md flowdelta-ranges.json flowdelta-codeql.yml; do
    check "analyze.sh writes $name" test -s "$RUNNER_TEMP/flowdelta/$name"
done
check "analyze.sh writes summary JSON by default" grep -q '"detail" : "summary"' "$RUNNER_TEMP/flowdelta/flowdelta.json"
check "analyze.sh lists the SARIF file" test "$(output_value "$GITHUB_OUTPUT" sarif-file)" = "$RUNNER_TEMP/flowdelta/flowdelta.sarif"
check "analyze.sh lists the JSON file" test "$(output_value "$GITHUB_OUTPUT" json-file)" = "$RUNNER_TEMP/flowdelta/flowdelta.json"

runner gate
check "analyze.sh succeeds when the gate trips" analyze FLOWDELTA_BASE="$base" FLOWDELTA_HEAD="$head" \
    FLOWDELTA_FAIL_ON="modified,any" FLOWDELTA_JSON_DETAIL=full FLOWDELTA_FORMATS=json
check "analyze.sh records exit code 2" test "$(output_value "$GITHUB_OUTPUT" exit-code)" = 2
check "analyze.sh keeps the exit code in a file" test "$(cat "$RUNNER_TEMP/flowdelta/exit-code")" = 2
check "analyze.sh passes json-detail full" fails grep -q '"detail"' "$RUNNER_TEMP/flowdelta/flowdelta.json"
check "finish.sh exits with the gate's code" exits 2 env FLOWDELTA_EXIT_CODE=2 "$action/finish.sh"

runner push
check "analyze.sh compares a push from the commit before it" analyze FLOWDELTA_EVENT_NAME=push \
    FLOWDELTA_PUSH_BEFORE="$base" FLOWDELTA_SHA="$head"
check "analyze.sh names both pushed commits" grep -q -- "-- $base $head" "$scratch/analyze.log"

# Each case is an assignment and the start of the error it must give.
for case in "FLOWDELTA_FORMATS=table,csv|Unknown format 'csv'" "FLOWDELTA_FAIL_ON=everything|Unknown fail-on" \
    "FLOWDELTA_JSON_DETAIL=tiny|json-detail must be" "FLOWDELTA_BASE=--report=/etc/passwd|'--report=/etc/passwd' is not" \
    "FLOWDELTA_HEAD=-x|'-x' is not a revision"; do
    bad=${case%%|*}
    runner invalid
    check "analyze.sh refuses $bad" fails analyze FLOWDELTA_BASE="$base" "$bad"
    check "analyze.sh says why it refuses $bad" grep -qF "::error::${case#*|}" "$scratch/analyze.log"
    check "analyze.sh runs nothing for $bad" test ! -e "$RUNNER_TEMP/flowdelta/exit-code"
done
runner new-branch
check "analyze.sh asks for a base on a push that starts a branch" fails analyze FLOWDELTA_EVENT_NAME=push \
    FLOWDELTA_PUSH_BEFORE=0000000000000000000000000000000000000000
check "analyze.sh says to set base" grep -q "Set base" "$scratch/analyze.log"

# --- comment.sh ---------------------------------------------------------------------------------------------------

printf '<!-- flowdelta:pr-comment -->\n## FlowDelta\n' > "$scratch/comment.md"
comment() {
    : > "$FAKE_GH_LOG"
    env FAKE_GH_MODE="$1" FLOWDELTA_REPOSITORY=owner/repo FLOWDELTA_PULL_REQUEST=7 \
        FLOWDELTA_COMMENT_FILE="$scratch/comment.md" "$action/comment.sh" > "$scratch/comment.log" 2>&1
}
check "comment.sh updates the marked comment" comment existing
check "comment.sh patches comment 4242" grep -q -- "--method PATCH repos/owner/repo/issues/comments/4242 -F body=@$scratch/comment.md" "$FAKE_GH_LOG"
check "comment.sh posts a new comment when none is marked" comment none
check "comment.sh posts to the pull request" grep -q -- "--method POST repos/owner/repo/issues/7/comments" "$FAKE_GH_LOG"
check "comment.sh only warns on HTTP 403" comment forbidden
check "comment.sh warns once" test "$(grep -c '::warning::' "$scratch/comment.log")" = 1
check "comment.sh fails on other errors" fails comment broken
check "comment.sh refuses a bad pull request number" fails quietly env FLOWDELTA_REPOSITORY=o/r \
    FLOWDELTA_PULL_REQUEST="7;x" FLOWDELTA_COMMENT_FILE="$scratch/comment.md" "$action/comment.sh"

check "finish.sh exits 0 for success" env FLOWDELTA_EXIT_CODE=0 "$action/finish.sh"
check "finish.sh fails without a status" fails quietly env FLOWDELTA_EXIT_CODE= "$action/finish.sh"

if (( failures > 0 )); then
    echo "$failures check(s) failed"
    exit 1
fi
echo "All action checks passed"
