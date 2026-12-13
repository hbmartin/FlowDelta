#!/bin/bash

# Runs one `flowdelta analyze` for the FlowDelta action. It writes the table, every requested format with --emit,
# and the pull request comment to a new directory under $RUNNER_TEMP, so two uses of the action in one job keep
# their own outputs, and records flowdelta's exit status as the `exit-code` output (and in the file `exit-code`)
# instead of exiting with it, so the summary, comment and SARIF upload still happen when a --fail-on condition holds.
# It fails itself only for invalid inputs, which validate.sh has already refused (recording exit-code 64, as
# flowdelta does for a usage error), an event that names no revisions (64) or a checkout it cannot analyze (1).
# Written for bash 3.2.
#
# Environment: FLOWDELTA_BINARY, FLOWDELTA_WORKING_DIRECTORY, FLOWDELTA_BASE, FLOWDELTA_HEAD, FLOWDELTA_FORMATS,
# FLOWDELTA_JSON_DETAIL, FLOWDELTA_FAIL_ON, FLOWDELTA_SARIF, FLOWDELTA_SCIP, FLOWDELTA_SCIP_ROOT,
# FLOWDELTA_EVENT_NAME, FLOWDELTA_PULL_REQUEST_BASE,
# FLOWDELTA_PULL_REQUEST_HEAD, FLOWDELTA_PUSH_BEFORE, FLOWDELTA_SHA, RUNNER_TEMP and GITHUB_OUTPUT.

set -euo pipefail

: "${RUNNER_TEMP:?}" "${GITHUB_OUTPUT:?}"

# shellcheck source=action/inputs.sh
. "$(dirname "${BASH_SOURCE[0]}")/inputs.sh"

# Records exit status $1 as the `exit-code` output, reports the rest of the arguments as an error, and fails the step.
stop() {
    local status=$1
    shift
    echo "exit-code=$status" >> "$GITHUB_OUTPUT"
    echo "::error::$*" >&2
    exit 1
}

# An invalid input: flowdelta's usage error status.
usage_error() {
    stop 64 "$@"
}

# A checkout or environment flowdelta cannot work with.
fail() {
    stop 1 "$@"
}

binary=${FLOWDELTA_BINARY:-}
[[ -n $binary ]] || fail "No flowdelta binary was installed."
directory=${FLOWDELTA_WORKING_DIRECTORY:-.}

# A revision must not look like an option.
check_revision() {
    is_revision "$1" || usage_error "'$1' is not a revision."
}

if [[ ${FLOWDELTA_EVENT_NAME:-} == pull_request_target ]]; then
    usage_error "pull_request_target is not supported: it runs with a write token, and analyzing the pull request" \
        "means checking out its untrusted code. Run the action on pull_request."
fi

is_json_detail "${FLOWDELTA_JSON_DETAIL:-}" \
    || usage_error "json-detail must be full or summary, not '${FLOWDELTA_JSON_DETAIL}'."

# The formats to write, each between spaces, and flowdelta's arguments for them. The comment is always written: it
# is the step summary too.
requested=" table "
emits=()
formats=${FLOWDELTA_FORMATS:-}
if [[ ${FLOWDELTA_SARIF:-} == true ]]; then
    formats="$formats sarif"
fi
for format in $(words "$formats") pr-comment; do
    file_name "$format" > /dev/null \
        || usage_error "Unknown format '$format': use table, json, mermaid, markdown, sarif, ranges, codeql-ranges" \
            "or pr-comment."
    [[ $requested == *" $format "* ]] && continue
    requested="$requested$format "
done

conditions=()
for condition in $(words "${FLOWDELTA_FAIL_ON:-}"); do
    is_condition "$condition" \
        || usage_error "Unknown fail-on condition '$condition': use added, removed, modified, affected," \
            "behavioral, tangled or any."
    conditions+=(--fail-on "$condition")
done

indexes=()
while IFS= read -r index; do
    is_path "$index" || usage_error "Invalid scip index '$index': a path must not start with -."
    indexes+=(--scip "$index")
done < <(words "${FLOWDELTA_SCIP:-}")
scip_root=${FLOWDELTA_SCIP_ROOT:-}
is_scip_root "$scip_root" || usage_error "Invalid scip-root '$scip_root': use a path without whitespace or a leading -."
if [[ -n $scip_root ]]; then
    (( ${#indexes[@]} > 0 )) || usage_error "scip-root applies to scip indexes, so set scip."
    indexes+=(--scip-root "$scip_root")
fi
if [[ ${indexes[0]:-} == --scip ]]; then
    indexes+=(--group-by-concern)
fi

base=${FLOWDELTA_BASE:-}
head=${FLOWDELTA_HEAD:-}
use_merge_base=false
if [[ -n $base ]]; then
    target=${head:-HEAD}
elif [[ ${FLOWDELTA_EVENT_NAME:-} == pull_request ]]; then
    [[ -n ${FLOWDELTA_PULL_REQUEST_BASE:-} ]] || usage_error "The pull request event has no base commit; set base."
    # Three dots compare from the merge base, as the pull request's diff does.
    base=$FLOWDELTA_PULL_REQUEST_BASE
    target=${head:-${FLOWDELTA_PULL_REQUEST_HEAD:-HEAD}}
    use_merge_base=true
elif [[ ${FLOWDELTA_EVENT_NAME:-} == push && -n ${FLOWDELTA_PUSH_BEFORE:-} && ! ${FLOWDELTA_PUSH_BEFORE} =~ ^0+$ ]]; then
    base=$FLOWDELTA_PUSH_BEFORE
    target=${head:-${FLOWDELTA_SHA:-HEAD}}
else
    usage_error "Set base: this ${FLOWDELTA_EVENT_NAME:-unknown} event names no revisions to compare."
fi
check_revision "$base"
check_revision "$target"

[[ -d $directory ]] || fail "working-directory $directory does not exist."
repository_root=$(git -C "$directory" rev-parse --show-toplevel 2>/dev/null) \
    || fail "working-directory $directory is not a Git repository."
if [[ $(git -C "$directory" rev-parse --is-shallow-repository) == true ]]; then
    fail "The checkout in $directory is shallow, so it may lack the commits to compare. Check it out with" \
        "fetch-depth: 0 (actions/checkout)."
fi

# Pin the analyzed target before running the CLI so a moving branch or HEAD cannot change the upload's attribution.
sarif_target=
if [[ ${FLOWDELTA_EVENT_NAME:-} == pull_request && ${FLOWDELTA_SARIF:-} == true ]]; then
    sarif_target=$(git -C "$repository_root" rev-parse --verify --end-of-options "$target^{commit}" 2>/dev/null) \
        || fail "Could not resolve the SARIF analysis target '$target' to a commit."
    target=$sarif_target
fi
if [[ $use_merge_base == true ]]; then
    revisions=("$base...$target")
else
    revisions=("$base" "$target")
fi

output=$(mktemp -d "$RUNNER_TEMP/flowdelta.XXXXXX")
for format in $requested; do
    [[ $format == table ]] || emits+=(--emit "$format=$output/$(file_name "$format")")
done
arguments=(
    analyze -C "$directory" --format table -o "$output/flowdelta.txt"
    --json-detail "${FLOWDELTA_JSON_DETAIL:-summary}"
    ${emits[@]+"${emits[@]}"} ${conditions[@]+"${conditions[@]}"} ${indexes[@]+"${indexes[@]}"}
    -- "${revisions[@]}"
)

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
    echo "sarif-target=$sarif_target"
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
