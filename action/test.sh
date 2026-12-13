#!/bin/bash

# Tests the FlowDelta action's scripts locally, without GitHub: validate.sh, install.sh against a fake release
# served by a fake `gh`, analyze.sh and the SARIF checkout against a scratch repository with a real flowdelta,
# comment.sh against a fake `gh api`, and finish.sh. Run it with the bash the action may get (macOS: /bin/bash 3.2).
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

# Runs the command with its output in $scratch/step.log.
logged() {
    "$@" > "$scratch/step.log" 2>&1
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

# A fake `gh` on PATH that logs its arguments to $FAKE_GH_LOG. `release download` copies from $FAKE_RELEASE, and
# `attestation verify` succeeds unless $FAKE_ATTESTATION is fail. `api` answers by $FAKE_GH_MODE: forbidden (HTTP 403)
# or broken (HTTP 500); otherwise it returns $FAKE_LIVE_HEAD for a PR's head, filters $FAKE_COMMENTS for a listing,
# and copies a body sent with -F body=@FILE to $FAKE_BODY.
mkdir -p "$scratch/bin"
cat > "$scratch/bin/gh" <<'FAKE'
#!/bin/bash
set -euo pipefail
echo "$*" >> "$FAKE_GH_LOG"
if [[ $1 == attestation ]]; then
    [[ ${FAKE_ATTESTATION:-ok} == ok ]] || { echo "gh: attestation verification failed" >&2; exit 1; }
    exit 0
fi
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
if [[ $1 == api && $2 == repos/*/pulls/* ]]; then
    printf '%s\n' "$FAKE_LIVE_HEAD"
    exit 0
fi
filter=
while (( $# > 0 )); do
    case "$1" in
        --jq) filter=$2; shift 2 ;;
        -F) if [[ $2 == body=@* ]]; then cp "${2#body=@}" "$FAKE_BODY"; fi; shift 2 ;;
        *) shift ;;
    esac
done
if [[ -n $filter ]]; then
    jq -r "$filter" "$FAKE_COMMENTS"
fi
exit 0
FAKE
chmod +x "$scratch/bin/gh"
export PATH="$scratch/bin:$PATH" FAKE_GH_LOG="$scratch/gh.log" GH_TOKEN=test-token

# --- validate.sh --------------------------------------------------------------------------------------------------

validate() {
    env "$@" "$action/validate.sh" > "$scratch/validate.log" 2>&1
}

runner valid
check "validate.sh accepts the defaults" validate
check "validate.sh records no exit code for valid inputs" test -z "$(output_value "$GITHUB_OUTPUT" exit-code)"
check "validate.sh accepts every valid value" validate FLOWDELTA_VERSION=v0.4.0 FLOWDELTA_VERIFY_ATTESTATION=true \
    FLOWDELTA_BUILD_FROM_SOURCE=false FLOWDELTA_BASE=main FLOWDELTA_HEAD=HEAD~1 \
    FLOWDELTA_FORMATS="json, sarif mermaid,markdown ranges codeql-ranges pr-comment table" FLOWDELTA_JSON_DETAIL=full \
    FLOWDELTA_FAIL_ON="added removed,modified affected behavioral tangled any" FLOWDELTA_COMMENT=false \
    FLOWDELTA_COMMENT_AUTHOR=octo-user FLOWDELTA_COMMENT_KEY=docs_1.x-y FLOWDELTA_SARIF=true FLOWDELTA_EVENT_NAME=push \
    FLOWDELTA_SCIP="index.scip, go/index.scip" FLOWDELTA_SCIP_ROOT=crates/cart
check "validate.sh accepts latest" validate FLOWDELTA_VERSION=latest

# Each case is an assignment and the start of the error it must give, after the last "|".
for case in "FLOWDELTA_VERSION=../../x|version must be latest or a release" \
    "FLOWDELTA_VERIFY_ATTESTATION=yes|verify-attestation must be true or false, not 'yes'" \
    "FLOWDELTA_BUILD_FROM_SOURCE=maybe|build-from-source must be true or false" \
    "FLOWDELTA_COMMENT=1|comment must be true or false" "FLOWDELTA_SARIF=on|sarif must be true or false" \
    "FLOWDELTA_BASE=--report=/etc/passwd|base '--report=/etc/passwd' is not a revision" \
    "FLOWDELTA_HEAD=-x|head '-x' is not a revision" "FLOWDELTA_HEAD=a b|head 'a b' is not a revision" \
    "FLOWDELTA_FORMATS=table,csv|Unknown format 'csv'" "FLOWDELTA_FORMATS=*|Unknown format '*'" \
    "FLOWDELTA_JSON_DETAIL=tiny|json-detail must be" "FLOWDELTA_FAIL_ON=everything|Unknown fail-on" \
    'FLOWDELTA_COMMENT_AUTHOR=x") | .id, ("|Invalid comment-author' "FLOWDELTA_COMMENT_KEY=a b|Invalid comment-key" \
    "FLOWDELTA_COMMENT_KEY=-->|Invalid comment-key" "FLOWDELTA_SCIP=a.scip,--report=x|Invalid scip index" \
    "FLOWDELTA_SCIP_ROOT=src|scip-root applies to scip indexes" \
    "FLOWDELTA_EVENT_NAME=pull_request_target|pull_request_target is not supported"; do
    bad=${case%|*}
    runner invalid-input
    check "validate.sh refuses $bad" fails validate "$bad"
    check "validate.sh says why it refuses $bad" grep -qF "::error::${case##*|}" "$scratch/validate.log"
    check "validate.sh records usage error 64 for $bad" test "$(output_value "$GITHUB_OUTPUT" exit-code)" = 64
done
runner several
check "validate.sh refuses several invalid inputs" fails validate FLOWDELTA_BUILD_FROM_SOURCE=maybe \
    FLOWDELTA_COMMENT_KEY="a b" FLOWDELTA_FAIL_ON="any, everything"
check "validate.sh reports each of them" test "$(grep -c '::error::' "$scratch/validate.log")" = 3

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

    # An action source whose FlowDeltaVersion.swift says $1.
    action_source() {
        mkdir -p "$scratch/source-$1/Sources/FlowDeltaCore"
        printf 'public enum FlowDeltaVersion {\n    public static let current = "%s"\n}\n' "$1" \
            > "$scratch/source-$1/Sources/FlowDeltaCore/FlowDeltaVersion.swift"
        echo "$scratch/source-$1"
    }

    runner install
    : > "$FAKE_GH_LOG"
    check "install.sh installs the release of the action's own source" env FLOWDELTA_VERSION= \
        FLOWDELTA_ACTION_REPOSITORY=owner/flowdelta FLOWDELTA_BUILD_FROM_SOURCE=false \
        GITHUB_ACTION_PATH="$(action_source 0.4.0)" "$action/install.sh"
    installed=$(output_value "$GITHUB_OUTPUT" binary)
    check "install.sh reports the binary" test "$installed" = "$RUNNER_TEMP/flowdelta-release/bin/flowdelta"
    check "install.sh adds it to PATH" grep -qx "$RUNNER_TEMP/flowdelta-release/bin" "$GITHUB_PATH"
    check "install.sh downloads the tag from the action's repository" \
        grep -q -- "release download v0.4.0 --repo owner/flowdelta" "$FAKE_GH_LOG"

    check "install.sh verifies no attestation unless asked" fails grep -q attestation "$FAKE_GH_LOG"

    runner latest
    : > "$FAKE_GH_LOG"
    check "install.sh takes latest only when asked" env FLOWDELTA_VERSION=latest FLOWDELTA_REPOSITORY=owner/flowdelta \
        GITHUB_ACTION_PATH="$(action_source 0.4.0)" "$action/install.sh"
    check "install.sh asks gh for the latest release" grep -q -- "release download --repo owner/flowdelta" "$FAKE_GH_LOG"

    runner development
    check "install.sh refuses to guess a release for development source" fails logged env FLOWDELTA_VERSION= \
        FLOWDELTA_REPOSITORY=owner/flowdelta GITHUB_ACTION_PATH="$(action_source 0.5.0-dev)" "$action/install.sh"
    check "install.sh says how to choose" grep -q "0.5.0-dev.*has no release.*version.*build-from-source" \
        "$scratch/step.log"

    runner attested
    : > "$FAKE_GH_LOG"
    check "install.sh verifies the attestation when asked" env FLOWDELTA_VERSION=0.4.0 FLOWDELTA_VERIFY_ATTESTATION=true \
        FLOWDELTA_ACTION_REPOSITORY=owner/flowdelta GITHUB_ACTION_PATH="$root" "$action/install.sh"
    check "install.sh verifies against the action's repository" \
        grep -q -- "attestation verify $RUNNER_TEMP/flowdelta-release/$asset --repo owner/flowdelta" "$FAKE_GH_LOG"
    runner unattested
    check "install.sh refuses an asset whose attestation fails" fails logged env FAKE_ATTESTATION=fail \
        FLOWDELTA_VERSION=0.4.0 FLOWDELTA_VERIFY_ATTESTATION=true FLOWDELTA_REPOSITORY=owner/flowdelta \
        GITHUB_ACTION_PATH="$root" "$action/install.sh"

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
first_output=$(output_value "$GITHUB_OUTPUT" output-directory)
check "analyze.sh writes into a directory of its own under RUNNER_TEMP" test "${first_output%/*}" = "$RUNNER_TEMP"
check "analyze.sh writes the table there" test "$(output_value "$GITHUB_OUTPUT" table-file)" = "$first_output/flowdelta.txt"
check "a second use of the action in the job" analyze FLOWDELTA_BASE="$base" FLOWDELTA_HEAD="$head"
second_output=$(output_value "$GITHUB_OUTPUT" output-directory)
check "gets another directory" test "$second_output" != "$first_output"
check "and leaves the first use's outputs alone" test -s "$first_output/flowdelta.txt"

runner formats
check "analyze.sh writes every format in one run" analyze FLOWDELTA_BASE="$base" FLOWDELTA_HEAD="$head" \
    FLOWDELTA_FORMATS="json, sarif mermaid,markdown ranges codeql-ranges pr-comment table json"
check "analyze.sh runs flowdelta once with one --emit per format" test "$(grep -o -- '--emit' "$scratch/analyze.log" | wc -l | tr -d ' ')" = 7
outputs=$(output_value "$GITHUB_OUTPUT" output-directory)
for name in flowdelta.json flowdelta.sarif flowdelta.mmd flowdelta.md flowdelta-ranges.json flowdelta-codeql.yml; do
    check "analyze.sh writes $name" test -s "$outputs/$name"
done
check "analyze.sh writes summary JSON by default" grep -q '"detail" : "summary"' "$outputs/flowdelta.json"
check "analyze.sh lists the SARIF file" test "$(output_value "$GITHUB_OUTPUT" sarif-file)" = "$outputs/flowdelta.sarif"
check "analyze.sh lists the JSON file" test "$(output_value "$GITHUB_OUTPUT" json-file)" = "$outputs/flowdelta.json"

runner gate
check "analyze.sh succeeds when the gate trips" analyze FLOWDELTA_BASE="$base" FLOWDELTA_HEAD="$head" \
    FLOWDELTA_FAIL_ON="modified,any" FLOWDELTA_JSON_DETAIL=full FLOWDELTA_FORMATS=json
check "analyze.sh records exit code 2" test "$(output_value "$GITHUB_OUTPUT" exit-code)" = 2
outputs=$(output_value "$GITHUB_OUTPUT" output-directory)
check "analyze.sh keeps the exit code in a file" test "$(cat "$outputs/exit-code")" = 2
check "analyze.sh passes json-detail full" fails grep -q '"detail"' "$outputs/flowdelta.json"
gate_status=$(output_value "$GITHUB_OUTPUT" exit-code)

runner scip
# An empty file is an index without documents, so it enriches nothing and the analysis succeeds.
: > "$scratch/empty.scip"
check "analyze.sh passes scip indexes" analyze FLOWDELTA_BASE="$base" FLOWDELTA_HEAD="$head" \
    FLOWDELTA_SCIP="$scratch/empty.scip" FLOWDELTA_SCIP_ROOT=sub
check "analyze.sh names each index and the root" grep -qF -- "--scip $scratch/empty.scip --scip-root sub" \
    "$scratch/analyze.log"
check "analyze.sh records exit code 0 with an index" test "$(output_value "$GITHUB_OUTPUT" exit-code)" = 0

runner scip-report
scip_fixture="$root/Tests/FlowDeltaSCIPTests/Fixtures/go-calls"
scip_repository="$scratch/go-repository"
mkdir -p "$scip_repository/store"
git_in "$scip_repository" init -q --template=
cp "$scip_fixture/go.mod" "$scip_repository/go.mod"
printf 'package app\nfunc Run(n int) int { return n }\n' > "$scip_repository/app.go"
printf 'package store\nfunc Pick[T ~int](n T) T { return n }\n' > "$scip_repository/store/store.go"
git_in "$scip_repository" add -A
git_in "$scip_repository" commit -qm base
cp "$scip_fixture/app.go" "$scip_repository/app.go"
cp "$scip_fixture/store/store.go" "$scip_repository/store/store.go"
git_in "$scip_repository" add -A
git_in "$scip_repository" commit -qm target
cp "$scip_fixture/index.scip" "$scratch/go[1].scip"
: > "$scratch/go1.scip"
check "analyze.sh uses the literal index path" analyze FLOWDELTA_WORKING_DIRECTORY="$scip_repository" \
    FLOWDELTA_BASE=HEAD~1 FLOWDELTA_HEAD=HEAD FLOWDELTA_SCIP="$scratch/go[1].scip" FLOWDELTA_FORMATS=json
check "analyze.sh records exit code 0 with real index evidence" test "$(output_value "$GITHUB_OUTPUT" exit-code)" = 0
check "analyze.sh includes the newly indexed concern link in summary JSON" \
    grep -q '"reason" : "call"' "$(output_value "$GITHUB_OUTPUT" json-file)"

runner push
check "analyze.sh compares a push from the commit before it" analyze FLOWDELTA_EVENT_NAME=push \
    FLOWDELTA_PUSH_BEFORE="$base" FLOWDELTA_SHA="$head"
check "analyze.sh names both pushed commits" grep -q -- "-- $base $head" "$scratch/analyze.log"

# Each case is an assignment and the start of the error it must give.
for case in "FLOWDELTA_FORMATS=table,csv|Unknown format 'csv'" "FLOWDELTA_FAIL_ON=everything|Unknown fail-on" \
    "FLOWDELTA_JSON_DETAIL=tiny|json-detail must be" "FLOWDELTA_BASE=--report=/etc/passwd|'--report=/etc/passwd' is not" \
    "FLOWDELTA_HEAD=-x|'-x' is not a revision" "FLOWDELTA_SCIP=-x|Invalid scip index '-x'" \
    "FLOWDELTA_SCIP_ROOT=a b|Invalid scip-root" \
    "FLOWDELTA_EVENT_NAME=pull_request_target|pull_request_target is not supported"; do
    bad=${case%%|*}
    runner invalid
    check "analyze.sh refuses $bad" fails analyze FLOWDELTA_BASE="$base" "$bad"
    check "analyze.sh says why it refuses $bad" grep -qF "::error::${case#*|}" "$scratch/analyze.log"
    check "analyze.sh runs nothing for $bad" fails grep -q '^flowdelta ' "$scratch/analyze.log"
    check "analyze.sh records usage error 64 for $bad" test "$(output_value "$GITHUB_OUTPUT" exit-code)" = 64
done
runner new-branch
check "analyze.sh asks for a base on a push that starts a branch" fails analyze FLOWDELTA_EVENT_NAME=push \
    FLOWDELTA_PUSH_BEFORE=0000000000000000000000000000000000000000
check "analyze.sh says to set base" grep -q "Set base" "$scratch/analyze.log"

shallow="$scratch/shallow-clone"
git clone -q --depth 1 "file://$repository" "$shallow"
runner shallow
check "analyze.sh refuses a shallow checkout" fails logged env FLOWDELTA_BINARY="$binary" \
    FLOWDELTA_WORKING_DIRECTORY="$shallow" FLOWDELTA_BASE="$base" "$action/analyze.sh"
check "analyze.sh asks for fetch-depth: 0" grep -q "shallow.*fetch-depth: 0" "$scratch/step.log"
check "analyze.sh records error 1 for a shallow checkout" test "$(output_value "$GITHUB_OUTPUT" exit-code)" = 1

# --- sarif-checkout.sh ---------------------------------------------------------------------------------------------

# The base shifts the branch's changed condition down without touching the condition itself. An upload checked out
# on the event merge commit would use the wrong text for the PR head SARIF location and line fingerprint.
git_in "$repository" checkout -qb advanced-base "$base"
{
    printf '// Inserted on the base branch.\n\n'
    git_in "$repository" show "$base:Value.swift"
} > "$repository/Value.swift"
git_in "$repository" add Value.swift
git_in "$repository" commit -qm "shift condition on base"
advanced_base=$(git_in "$repository" rev-parse HEAD)
git_in "$repository" merge -q --no-ff --no-edit "$head"
event_merge=$(git_in "$repository" rev-parse HEAD)

prepare_sarif_checkout() {
    env FLOWDELTA_REPOSITORY_ROOT="$repository" \
        FLOWDELTA_OUTPUT_DIRECTORY="$(output_value "$GITHUB_OUTPUT" output-directory)" \
        FLOWDELTA_SARIF_TARGET="$(output_value "$GITHUB_OUTPUT" sarif-target)" \
        FLOWDELTA_PULL_REQUEST=7 FLOWDELTA_PULL_REQUEST_HEAD="$head" \
        FLOWDELTA_SHA="$event_merge" FLOWDELTA_REF=refs/pull/7/merge "$@" \
        bash "$action/sarif-checkout.sh" prepare > "$scratch/sarif-checkout.log" 2>&1
}

cleanup_sarif_checkout() {
    env FLOWDELTA_REPOSITORY_ROOT="$repository" \
        FLOWDELTA_OUTPUT_DIRECTORY="$(output_value "$GITHUB_OUTPUT" output-directory)" \
        bash "$action/sarif-checkout.sh" cleanup
}

runner sarif-pr-head
check "analyze.sh emits SARIF with default formats when upload is requested" analyze \
    FLOWDELTA_EVENT_NAME=pull_request FLOWDELTA_PULL_REQUEST_BASE="$advanced_base" \
    FLOWDELTA_PULL_REQUEST_HEAD="$head" FLOWDELTA_SARIF=true
sarif_file=$(output_value "$GITHUB_OUTPUT" sarif-file)
check "the automatic SARIF log exists" test -s "$sarif_file"
check "the analysis reports which target it used" test "$(output_value "$GITHUB_OUTPUT" sarif-target)" = "$head"
check "the uploader checkout uses the analyzed PR head" prepare_sarif_checkout
checkout=$(output_value "$GITHUB_OUTPUT" checkout-path)
check "the uploader receives the analyzed head SHA" test "$(output_value "$GITHUB_OUTPUT" sha)" = "$head"
check "the uploader receives the head ref" test "$(output_value "$GITHUB_OUTPUT" ref)" = refs/pull/7/head
check "the uploader checkout has the analyzed head SHA" test "$(git_in "$checkout" rev-parse HEAD)" = "$head"
check "the caller stays on the event merge" test "$(git_in "$repository" rev-parse HEAD)" = "$event_merge"
sarif_line=$(jq -r '.runs[0].results[] | select(.ruleId == "FD1001") | .locations[0].physicalLocation.region.startLine' "$sarif_file")
check "the SARIF line matches the changed condition in the uploader checkout" \
    test "$(sed -n "${sarif_line}p" "$checkout/Value.swift")" = '    if x > 1 {'
check "the same line points at different text in the event merge checkout" \
    test "$(sed -n "${sarif_line}p" "$repository/Value.swift")" != '    if x > 1 {'
check "the uploader checkout can be cleaned up" cleanup_sarif_checkout
check "cleanup removes the worktree" test ! -e "$checkout"
check "the SARIF log remains available after cleanup" test -s "$sarif_file"

runner sarif-pr-merge
check "analyze.sh resolves an explicit merge target" analyze FLOWDELTA_EVENT_NAME=pull_request \
    FLOWDELTA_BASE="$advanced_base" FLOWDELTA_HEAD=HEAD FLOWDELTA_SARIF=true
check "the uploader checkout supports the event merge target" prepare_sarif_checkout
checkout=$(output_value "$GITHUB_OUTPUT" checkout-path)
check "the uploader receives the merge ref" test "$(output_value "$GITHUB_OUTPUT" ref)" = refs/pull/7/merge
check "the uploader receives the merge SHA" test "$(output_value "$GITHUB_OUTPUT" sha)" = "$event_merge"
check "the uploader checkout has the merge SHA" test "$(git_in "$checkout" rev-parse HEAD)" = "$event_merge"
check "the merge checkout can be cleaned up" cleanup_sarif_checkout

runner sarif-unrelated
check "analyze.sh still writes a local SARIF log for an unrelated explicit target" analyze \
    FLOWDELTA_EVENT_NAME=pull_request FLOWDELTA_BASE="$base" FLOWDELTA_HEAD="$advanced_base" FLOWDELTA_SARIF=true
check "the uploader checkout refuses unrelated explicit targets" fails prepare_sarif_checkout
check "the refused target yields no ref or checkout to upload" test -z "$(output_value "$GITHUB_OUTPUT" checkout-path)"
check "the refused upload keeps its local SARIF log" test -s "$(output_value "$GITHUB_OUTPUT" sarif-file)"

# --- comment.sh ---------------------------------------------------------------------------------------------------

printf '<!-- flowdelta:pr-comment -->\n## FlowDelta\n' > "$scratch/comment.md"
export FAKE_COMMENTS="$scratch/comments.json" FAKE_BODY="$scratch/body.md"
# Writes the comments the fake gh lists: each argument is id:login:first line of the body.
comments() {
    local entry first=1
    {
        printf '['
        for entry in "$@"; do
            (( first )) || printf ','
            first=0
            printf '{"id":%s,"user":{"login":"%s"},"body":"%s\\nmore"}' "${entry%%:*}" \
                "$(echo "$entry" | cut -d: -f2)" "$(echo "$entry" | cut -d: -f3-)"
        done
        printf ']'
    } > "$FAKE_COMMENTS"
}
comment() {
    : > "$FAKE_GH_LOG"
    rm -f "$FAKE_BODY"
    env FAKE_GH_MODE="$1" FLOWDELTA_REPOSITORY=owner/repo FLOWDELTA_PULL_REQUEST=7 \
        FAKE_LIVE_HEAD="$head" FLOWDELTA_PULL_REQUEST_HEAD="$head" \
        FLOWDELTA_COMMENT_FILE="$scratch/comment.md" "${@:2}" "$action/comment.sh" > "$scratch/comment.log" 2>&1
}
marker='<!-- flowdelta:pr-comment -->'
bot='github-actions[bot]'

comments "1111:mallory:$marker" "4242:$bot:$marker"
check "comment.sh updates its own marked comment" comment ok
check "comment.sh patches comment 4242" grep -q -- "--method PATCH repos/owner/repo/issues/comments/4242" "$FAKE_GH_LOG"
check "comment.sh checks the live head immediately before patching" \
    test "$(sed -n '2p' "$FAKE_GH_LOG")" = "api repos/owner/repo/pulls/7 --jq .head.sha"
check "comment.sh leaves another author's marked comment alone" fails grep -q "comments/1111" "$FAKE_GH_LOG"
check "comment.sh sends the comment as it is" cmp -s "$FAKE_BODY" "$scratch/comment.md"

comments "1111:mallory:$marker"
check "comment.sh posts its own comment beside a spoofed marker" comment ok
check "comment.sh posts to the pull request" grep -q -- "--method POST repos/owner/repo/issues/7/comments" "$FAKE_GH_LOG"
check "comment.sh does not patch the spoofed comment" fails grep -q "PATCH" "$FAKE_GH_LOG"

comments "5555:octo-user:$marker" "4242:$bot:$marker"
check "comment.sh matches the comment-author it is given" comment ok FLOWDELTA_COMMENT_AUTHOR=octo-user
check "comment.sh patches that author's comment" grep -q -- "issues/comments/5555" "$FAKE_GH_LOG"

comments "4242:$bot:$marker"
check "comment.sh keeps a keyed comment apart" comment ok FLOWDELTA_COMMENT_KEY=docs
check "comment.sh posts a new keyed comment" grep -q -- "--method POST" "$FAKE_GH_LOG"
check "comment.sh marks it with the key" test "$(sed -n 1p "$FAKE_BODY")" = '<!-- flowdelta:pr-comment:docs -->'
check "comment.sh keeps the rest of the comment" test "$(sed -n 2p "$FAKE_BODY")" = '## FlowDelta'
comments "4242:$bot:$marker" "6666:$bot:<!-- flowdelta:pr-comment:docs -->" "7777:$bot:<!-- flowdelta:pr-comment:docs2 -->"
check "comment.sh updates the comment with its key" comment ok FLOWDELTA_COMMENT_KEY=docs
check "comment.sh patches comment 6666" grep -q -- "issues/comments/6666" "$FAKE_GH_LOG"
comments "6666:$bot:<!-- flowdelta:pr-comment:docs -->"
check "an unkeyed comment ignores keyed ones" comment ok
check "and posts its own" grep -q -- "--method POST" "$FAKE_GH_LOG"

comments "4242:$bot:$marker"
check "comment.sh skips a stale update" comment ok FAKE_LIVE_HEAD="$event_merge"
check "a stale update does not write the comment" test ! -e "$FAKE_BODY"
check "comment.sh explains the stale skip" grep -q "because its head changed" "$scratch/comment.log"
comments
check "comment.sh skips a stale first post too" comment ok FAKE_LIVE_HEAD="$event_merge"
check "a stale first post does not write the comment" test ! -e "$FAKE_BODY"
check "a key alone does not permit posting a stale default-head report" \
    comment ok FAKE_LIVE_HEAD="$event_merge" FLOWDELTA_COMMENT_KEY=docs
check "a stale keyed default-head report makes no write" test ! -e "$FAKE_BODY"
check "comment.sh preserves an explicitly keyed historical report" \
    comment ok FAKE_LIVE_HEAD="$event_merge" FLOWDELTA_BASE="$base" FLOWDELTA_HEAD="$head" FLOWDELTA_COMMENT_KEY=docs
check "and posts the keyed historical comment" grep -q -- "--method POST" "$FAKE_GH_LOG"
check "the explicit keyed range does not need a live-head check" fails grep -q "repos/owner/repo/pulls/7" "$FAKE_GH_LOG"
check "comment.sh fails closed without a live head" fails comment ok FAKE_LIVE_HEAD=
check "and makes no write" test ! -e "$FAKE_BODY"

comments
check "comment.sh only warns on HTTP 403" comment forbidden
check "comment.sh warns once" test "$(grep -c '::warning::' "$scratch/comment.log")" = 1
check "comment.sh fails on other errors" fails comment broken
for bad in "FLOWDELTA_PULL_REQUEST=7;x" 'FLOWDELTA_COMMENT_AUTHOR=x") | .id, ("' "FLOWDELTA_COMMENT_KEY=a b" \
    "FLOWDELTA_COMMENT_KEY=-->"; do
    check "comment.sh refuses $bad" fails comment ok "$bad"
    check "comment.sh calls no API for $bad" test ! -s "$FAKE_GH_LOG"
done

# --- finish.sh ----------------------------------------------------------------------------------------------------

# Runs finish.sh after the steps the arguments describe: validate, install, analyze and the step summary succeeded
# unless an assignment says otherwise, and the comment and SARIF upload were skipped.
finish() {
    env FLOWDELTA_VALIDATE_OUTCOME=success FLOWDELTA_INSTALL_OUTCOME=success FLOWDELTA_ANALYZE_OUTCOME=success \
        FLOWDELTA_SUMMARY_OUTCOME=success FLOWDELTA_COMMENT_OUTCOME=skipped FLOWDELTA_SARIF_OUTCOME=skipped "$@" \
        "$action/finish.sh" > "$scratch/finish.log" 2>&1
}

# Each case is the exit code the action must end with and record, and the steps' outcomes and analysis status.
for case in "0|FLOWDELTA_ANALYZE_EXIT_CODE=0" "2|FLOWDELTA_ANALYZE_EXIT_CODE=$gate_status" \
    "1|FLOWDELTA_ANALYZE_EXIT_CODE=1" "64|FLOWDELTA_ANALYZE_EXIT_CODE=64" \
    "64|FLOWDELTA_VALIDATE_OUTCOME=failure FLOWDELTA_INSTALL_OUTCOME=skipped FLOWDELTA_ANALYZE_OUTCOME=skipped" \
    "1|FLOWDELTA_INSTALL_OUTCOME=failure FLOWDELTA_ANALYZE_OUTCOME=skipped FLOWDELTA_SUMMARY_OUTCOME=skipped" \
    "64|FLOWDELTA_ANALYZE_OUTCOME=failure FLOWDELTA_ANALYZE_EXIT_CODE=64" \
    "1|FLOWDELTA_ANALYZE_OUTCOME=failure FLOWDELTA_ANALYZE_EXIT_CODE=1" "1|FLOWDELTA_ANALYZE_OUTCOME=failure" \
    "1|FLOWDELTA_ANALYZE_EXIT_CODE=" "1|FLOWDELTA_ANALYZE_EXIT_CODE=0 FLOWDELTA_COMMENT_OUTCOME=failure" \
    "1|FLOWDELTA_ANALYZE_EXIT_CODE=0 FLOWDELTA_SARIF_OUTCOME=failure" \
    "1|FLOWDELTA_ANALYZE_EXIT_CODE=0 FLOWDELTA_SUMMARY_OUTCOME=failure" \
    "2|FLOWDELTA_ANALYZE_EXIT_CODE=2 FLOWDELTA_COMMENT_OUTCOME=failure" \
    "0|FLOWDELTA_ANALYZE_EXIT_CODE=0 FLOWDELTA_COMMENT_OUTCOME=success FLOWDELTA_SARIF_OUTCOME=success" \
    "1|FLOWDELTA_VALIDATE_OUTCOME=cancelled FLOWDELTA_INSTALL_OUTCOME=skipped FLOWDELTA_ANALYZE_OUTCOME=skipped"; do
    expected=${case%%|*}
    read -r -a assignments <<< "${case#*|}"
    runner finish
    check "finish.sh exits $expected after ${case#*|}" exits "$expected" finish "${assignments[@]}"
    check "finish.sh records exit-code $expected after ${case#*|}" \
        test "$(output_value "$GITHUB_OUTPUT" exit-code)" = "$expected"
done
runner finish-comment
finish FLOWDELTA_ANALYZE_EXIT_CODE=0 FLOWDELTA_COMMENT_OUTCOME=failure || true
check "finish.sh names the step that failed after a clean analysis" \
    grep -qF "::error::flowdelta passed, but commenting on the pull request failed." "$scratch/finish.log"
finish FLOWDELTA_ANALYZE_EXIT_CODE=0 FLOWDELTA_SUMMARY_OUTCOME=failure FLOWDELTA_COMMENT_OUTCOME=failure \
    FLOWDELTA_SARIF_OUTCOME=failure || true
check "finish.sh names each step that failed" grep -qF "::error::flowdelta passed, but writing the step summary,\
 commenting on the pull request and uploading SARIF failed." "$scratch/finish.log"
runner finish-gate
finish FLOWDELTA_ANALYZE_EXIT_CODE=2 || true
check "finish.sh says a fail-on condition holds" grep -q "::error::A FlowDelta fail-on condition holds" \
    "$scratch/finish.log"
runner finish-validate
finish FLOWDELTA_VALIDATE_OUTCOME=failure FLOWDELTA_INSTALL_OUTCOME=skipped FLOWDELTA_ANALYZE_OUTCOME=skipped || true
check "finish.sh leaves an earlier step's error to that step" fails grep -q "::error::" "$scratch/finish.log"

if (( failures > 0 )); then
    echo "$failures check(s) failed"
    exit 1
fi
echo "All action checks passed"
