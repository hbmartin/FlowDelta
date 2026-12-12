#!/bin/bash

# Checks every input of the FlowDelta action, and the event, before anything is installed or run, and reports each
# one that is invalid. If any is, it records exit-code 64 (flowdelta's usage error status) as its `exit-code` output
# and fails the step. Written for bash 3.2.
#
# Environment: FLOWDELTA_VERSION, FLOWDELTA_VERIFY_ATTESTATION, FLOWDELTA_BUILD_FROM_SOURCE, FLOWDELTA_BASE,
# FLOWDELTA_HEAD, FLOWDELTA_FORMATS, FLOWDELTA_JSON_DETAIL, FLOWDELTA_FAIL_ON, FLOWDELTA_COMMENT,
# FLOWDELTA_COMMENT_AUTHOR, FLOWDELTA_COMMENT_KEY, FLOWDELTA_SARIF, FLOWDELTA_SCIP, FLOWDELTA_SCIP_ROOT,
# FLOWDELTA_EVENT_NAME and GITHUB_OUTPUT.

set -euo pipefail

: "${GITHUB_OUTPUT:?}"

# shellcheck source=action/inputs.sh
. "$(dirname "${BASH_SOURCE[0]}")/inputs.sh"

invalid=0

# Reports an invalid input.
reject() {
    echo "::error::$*" >&2
    invalid=$((invalid + 1))
}

# Rejects boolean input $1 unless its value $2 is true, false or empty.
check_boolean() {
    is_boolean "$2" || reject "$1 must be true or false, not '$2'."
}

if [[ ${FLOWDELTA_EVENT_NAME:-} == pull_request_target ]]; then
    reject "pull_request_target is not supported: it runs with a write token, and analyzing the pull request means" \
        "checking out its untrusted code. Run the action on pull_request."
fi

is_version "${FLOWDELTA_VERSION:-}" \
    || reject "version must be latest or a release such as 0.4.0, not '${FLOWDELTA_VERSION:-}'."
check_boolean verify-attestation "${FLOWDELTA_VERIFY_ATTESTATION:-}"
check_boolean build-from-source "${FLOWDELTA_BUILD_FROM_SOURCE:-}"
check_boolean comment "${FLOWDELTA_COMMENT:-}"
check_boolean sarif "${FLOWDELTA_SARIF:-}"

is_revision "${FLOWDELTA_BASE:-}" || reject "base '${FLOWDELTA_BASE:-}' is not a revision."
is_revision "${FLOWDELTA_HEAD:-}" || reject "head '${FLOWDELTA_HEAD:-}' is not a revision."

# Read line by line, so a word such as * is never expanded as a file name.
while IFS= read -r format; do
    file_name "$format" > /dev/null \
        || reject "Unknown format '$format': use table, json, mermaid, markdown, sarif, ranges, codeql-ranges or" \
            "pr-comment."
done < <(words "${FLOWDELTA_FORMATS:-}")

is_json_detail "${FLOWDELTA_JSON_DETAIL:-}" \
    || reject "json-detail must be full or summary, not '${FLOWDELTA_JSON_DETAIL:-}'."

while IFS= read -r condition; do
    is_condition "$condition" \
        || reject "Unknown fail-on condition '$condition': use added, removed, modified, affected, behavioral," \
            "tangled or any."
done < <(words "${FLOWDELTA_FAIL_ON:-}")

while IFS= read -r index; do
    is_path "$index" || reject "Invalid scip index '$index': a path must not start with -."
done < <(words "${FLOWDELTA_SCIP:-}")
is_scip_root "${FLOWDELTA_SCIP_ROOT:-}" \
    || reject "Invalid scip-root '${FLOWDELTA_SCIP_ROOT:-}': use a path without whitespace or a leading -."
if [[ -n ${FLOWDELTA_SCIP_ROOT:-} && -z $(words "${FLOWDELTA_SCIP:-}") ]]; then
    reject "scip-root applies to scip indexes, so set scip."
fi

author=${FLOWDELTA_COMMENT_AUTHOR:-github-actions[bot]}
is_login "$author" || reject "Invalid comment-author '$author': use a GitHub login, such as github-actions[bot]."
is_comment_key "${FLOWDELTA_COMMENT_KEY:-}" \
    || reject "Invalid comment-key '${FLOWDELTA_COMMENT_KEY:-}': use up to 64 letters, digits, dots, dashes and" \
        "underscores."

if (( invalid > 0 )); then
    echo "exit-code=64" >> "$GITHUB_OUTPUT"
    exit 1
fi
echo "The action's inputs are valid."
