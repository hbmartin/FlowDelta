#!/bin/bash

# Posts the FlowDelta pull request comment, or updates the comment that already starts with its marker, through
# `gh api`. A 403, which a token without `pull-requests: write` gets (as on pull requests from forks), is only a
# warning. Written for bash 3.2.
#
# Environment: FLOWDELTA_REPOSITORY (owner/name), FLOWDELTA_PULL_REQUEST (its number), FLOWDELTA_COMMENT_FILE and
# GH_TOKEN.

set -euo pipefail

# PullRequestCommentExporter.marker: the first line of every FlowDelta comment.
marker='<!-- flowdelta:pr-comment -->'

repository=${FLOWDELTA_REPOSITORY:?}
number=${FLOWDELTA_PULL_REQUEST:?}
file=${FLOWDELTA_COMMENT_FILE:?}
[[ $repository =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "::error::Invalid repository '$repository'." >&2; exit 1; }
[[ $number =~ ^[0-9]+$ ]] || { echo "::error::Invalid pull request number '$number'." >&2; exit 1; }
[[ -f $file ]] || { echo "::error::No comment at $file." >&2; exit 1; }

errors=$(mktemp)
listing=$(mktemp)
trap 'rm -f "$errors" "$listing"' EXIT

# Runs `gh api` with the arguments given. On a 403, warns and ends the script successfully; on another failure,
# reports gh's error and ends it with status 1.
api() {
    if gh api "$@" 2>"$errors"; then
        return 0
    fi
    if grep -q 'HTTP 403' "$errors"; then
        echo "::warning::FlowDelta could not comment on pull request #$number (HTTP 403). The token needs" \
            "pull-requests: write; pull requests from forks get a read-only token." >&2
        exit 0
    fi
    echo "::error::FlowDelta could not comment on pull request #$number: $(tr '\n' ' ' < "$errors")" >&2
    exit 1
}

# Not in a command substitution, so a 403 ends the script here.
api --paginate "repos/$repository/issues/$number/comments" \
    --jq ".[] | select(.body | startswith(\"$marker\")) | .id" > "$listing"
existing=$(sed -n '1p' "$listing")

if [[ $existing =~ ^[0-9]+$ ]]; then
    api --method PATCH "repos/$repository/issues/comments/$existing" -F "body=@$file" --silent
    echo "Updated FlowDelta comment $existing on pull request #$number"
else
    api --method POST "repos/$repository/issues/$number/comments" -F "body=@$file" --silent
    echo "Posted the FlowDelta comment on pull request #$number"
fi
