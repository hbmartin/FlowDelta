#!/bin/bash

# Posts the FlowDelta pull request comment, or updates the one this action posted before, through `gh api`. Only a
# comment by FLOWDELTA_COMMENT_AUTHOR (the token's identity: github-actions[bot] for GITHUB_TOKEN) that starts with
# the marker is updated, so a comment someone else posts with the marker is never taken over. FLOWDELTA_COMMENT_KEY
# puts a key in the marker, so each key keeps a comment of its own. A 403, which a token without
# `pull-requests: write` gets (as on pull requests from forks), is only a warning. Written for bash 3.2.
#
# Environment: FLOWDELTA_REPOSITORY (owner/name), FLOWDELTA_PULL_REQUEST (its number), FLOWDELTA_COMMENT_FILE,
# FLOWDELTA_COMMENT_AUTHOR (default github-actions[bot]), FLOWDELTA_COMMENT_KEY (optional) and GH_TOKEN.

set -euo pipefail

invalid() {
    echo "::error::$*" >&2
    exit 1
}

# PullRequestCommentExporter.marker: the first line of every FlowDelta comment.
exporter_marker='<!-- flowdelta:pr-comment -->'

repository=${FLOWDELTA_REPOSITORY:?}
number=${FLOWDELTA_PULL_REQUEST:?}
file=${FLOWDELTA_COMMENT_FILE:?}
author=${FLOWDELTA_COMMENT_AUTHOR:-github-actions[bot]}
key=${FLOWDELTA_COMMENT_KEY:-}
[[ $repository =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || invalid "Invalid repository '$repository'."
[[ $number =~ ^[0-9]+$ ]] || invalid "Invalid pull request number '$number'."
[[ -f $file ]] || invalid "No comment at $file."
# A GitHub login, or an app's bot login such as github-actions[bot]. The jq filter below names it, so it must be
# exactly this.
[[ $author =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}(\[bot\])?$ ]] || invalid "Invalid comment-author '$author'."
[[ -z $key || $key =~ ^[A-Za-z0-9._-]{1,64}$ ]] \
    || invalid "Invalid comment-key '$key': use up to 64 letters, digits, dots, dashes and underscores."

errors=$(mktemp)
listing=$(mktemp)
body=$(mktemp)
trap 'rm -f "$errors" "$listing" "$body"' EXIT

# The marker this comment starts with; a keyed marker never starts with the plain one, or with another key's.
if [[ -n $key ]]; then
    marker="<!-- flowdelta:pr-comment:$key -->"
    {
        echo "$marker"
        if [[ $(head -n 1 "$file") == "$exporter_marker" ]]; then
            tail -n +2 "$file"
        else
            cat "$file"
        fi
    } > "$body"
else
    marker=$exporter_marker
    cp "$file" "$body"
fi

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

# Not in a command substitution, so a 403 ends the script here. A marker ends with " -->" and a key has neither
# spaces nor ">", so no marker starts with another.
api --paginate "repos/$repository/issues/$number/comments" \
    --jq ".[] | select(.user.login == \"$author\" and (.body | startswith(\"$marker\"))) | .id" > "$listing"
existing=$(sed -n '1p' "$listing")

if [[ $existing =~ ^[0-9]+$ ]]; then
    api --method PATCH "repos/$repository/issues/comments/$existing" -F "body=@$body" --silent
    echo "Updated FlowDelta comment $existing on pull request #$number"
else
    api --method POST "repos/$repository/issues/$number/comments" -F "body=@$body" --silent
    echo "Posted the FlowDelta comment on pull request #$number"
fi
