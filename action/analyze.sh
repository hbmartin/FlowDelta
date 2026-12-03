#!/bin/bash

# Runs one `flowdelta analyze` for the FlowDelta action. It writes the table, every requested format with --emit,
# and the pull request comment to $RUNNER_TEMP/flowdelta, and records flowdelta's exit status as the `exit-code`
# output (and in the file `exit-code`) instead of exiting with it, so the summary, comment and SARIF upload still
# happen when a --fail-on condition holds. It fails itself only for invalid inputs. Written for bash 3.2.
#
# Environment: FLOWDELTA_BINARY, FLOWDELTA_WORKING_DIRECTORY, FLOWDELTA_BASE, FLOWDELTA_HEAD, FLOWDELTA_FORMATS,
# FLOWDELTA_JSON_DETAIL, FLOWDELTA_FAIL_ON, FLOWDELTA_EVENT_NAME, FLOWDELTA_PULL_REQUEST_BASE,
# FLOWDELTA_PULL_REQUEST_HEAD, FLOWDELTA_PUSH_BEFORE, FLOWDELTA_SHA, RUNNER_TEMP and GITHUB_OUTPUT.

set -euo pipefail

fail() {
    echo "::error::$*" >&2
    exit 1
}

: "${RUNNER_TEMP:?}" "${GITHUB_OUTPUT:?}"
binary=${FLOWDELTA_BINARY:?}
directory=${FLOWDELTA_WORKING_DIRECTORY:-.}
output="$RUNNER_TEMP/flowdelta"

# The file each format is written to.
file_name() {
    case "$1" in
        table) echo flowdelta.txt ;;
        json) echo flowdelta.json ;;
        mermaid) echo flowdelta.mmd ;;
        markdown) echo flowdelta.md ;;
        sarif) echo flowdelta.sarif ;;
        ranges) echo flowdelta-ranges.json ;;
        codeql-ranges) echo flowdelta-codeql.yml ;;
        pr-comment) echo flowdelta-comment.md ;;
        *) return 1 ;;
    esac
}

# Splits a list separated by commas, spaces or line breaks into words, one per line.
words() {
    printf '%s\n' "$1" | tr ',\t' '  ' | tr ' ' '\n' | sed '/^$/d'
}

# A revision must not look like an option.
check_revision() {
    [[ $1 != -* && $1 != *[[:space:]]* ]] || fail "'$1' is not a revision."
}

case "${FLOWDELTA_JSON_DETAIL:-summary}" in
    full | summary) ;;
    *) fail "json-detail must be full or summary, not '${FLOWDELTA_JSON_DETAIL}'." ;;
esac

[[ -d $directory ]] || fail "working-directory $directory does not exist."
repository_root=$(git -C "$directory" rev-parse --show-toplevel) || fail "working-directory $directory is not a Git repository."

rm -rf "$output"
mkdir -p "$output"

arguments=(
    analyze -C "$directory" --format table -o "$output/flowdelta.txt"
    --json-detail "${FLOWDELTA_JSON_DETAIL:-summary}"
)
# The formats written so far, each between spaces. The comment is always written: it is the step summary too.
requested=" table "
for format in $(words "${FLOWDELTA_FORMATS:-}") pr-comment; do
    name=$(file_name "$format") \
        || fail "Unknown format '$format': use table, json, mermaid, markdown, sarif, ranges, codeql-ranges or pr-comment."
    [[ $requested == *" $format "* ]] && continue
    arguments+=(--emit "$format=$output/$name")
    requested="$requested$format "
done

for condition in $(words "${FLOWDELTA_FAIL_ON:-}"); do
    case "$condition" in
        added | removed | modified | affected | behavioral | tangled | any) arguments+=(--fail-on "$condition") ;;
        *) fail "Unknown fail-on condition '$condition': use added, removed, modified, affected, behavioral, tangled or any." ;;
    esac
done

base=${FLOWDELTA_BASE:-}
head=${FLOWDELTA_HEAD:-}
revisions=()
if [[ -n $base ]]; then
    revisions=("$base" "${head:-HEAD}")
elif [[ ${FLOWDELTA_EVENT_NAME:-} == pull_request || ${FLOWDELTA_EVENT_NAME:-} == pull_request_target ]]; then
    [[ -n ${FLOWDELTA_PULL_REQUEST_BASE:-} ]] || fail "The pull request event has no base commit; set base."
    # Three dots compare from the merge base, as the pull request's diff does.
    revisions=("$FLOWDELTA_PULL_REQUEST_BASE...${head:-${FLOWDELTA_PULL_REQUEST_HEAD:-HEAD}}")
elif [[ ${FLOWDELTA_EVENT_NAME:-} == push && -n ${FLOWDELTA_PUSH_BEFORE:-} && ! ${FLOWDELTA_PUSH_BEFORE} =~ ^0+$ ]]; then
    revisions=("$FLOWDELTA_PUSH_BEFORE" "${head:-${FLOWDELTA_SHA:-HEAD}}")
else
    fail "Set base: this ${FLOWDELTA_EVENT_NAME:-unknown} event names no revisions to compare."
fi
for revision in "${revisions[@]}"; do
    check_revision "$revision"
done
arguments+=(-- "${revisions[@]}")

echo "flowdelta ${arguments[*]}"
set +e
"$binary" "${arguments[@]}"
status=$?
set -e
echo "$status" > "$output/exit-code"

if [[ -f $output/flowdelta.txt ]]; then
    cat "$output/flowdelta.txt"
fi

{
    echo "exit-code=$status"
    echo "output-directory=$output"
    echo "repository-root=$repository_root"
    for format in table pr-comment json sarif; do
        name=$(file_name "$format")
        if [[ $requested == *" $format "* && -f $output/$name ]]; then
            case "$format" in
                pr-comment) echo "comment-file=$output/$name" ;;
                *) echo "$format-file=$output/$name" ;;
            esac
        fi
    done
} >> "$GITHUB_OUTPUT"
