#!/bin/bash

# Give CodeQL's uploader the same tree and ref as FlowDelta's analysis. The caller's checkout stays in place.
# Written for bash 3.2.

set -euo pipefail

# shellcheck source=action/inputs.sh
. "$(dirname "${BASH_SOURCE[0]}")/inputs.sh"

repository=${FLOWDELTA_REPOSITORY_ROOT:?}
checkout="${FLOWDELTA_OUTPUT_DIRECTORY:?}/sarif-checkout"

if [[ $1 == cleanup ]]; then
    if [[ -e $checkout/.git ]]; then
        git -C "$repository" worktree remove --force "$checkout"
    fi
    exit 0
fi

target=${FLOWDELTA_SARIF_TARGET:?}
number=${FLOWDELTA_PULL_REQUEST:?}
if ! is_commit_id "$target" || [[ ! $number =~ ^[0-9]+$ ]]; then
    echo "::error::Could not identify the analyzed commit and pull request for SARIF upload." >&2
    exit 1
fi

merge_ref="refs/pull/$number/merge"
if [[ $target == "${FLOWDELTA_PULL_REQUEST_HEAD:-}" ]]; then
    ref="refs/pull/$number/head"
elif [[ $target == "${FLOWDELTA_SHA:-}" && ${FLOWDELTA_REF:-} == "$merge_ref" ]]; then
    ref=$merge_ref
else
    echo "::error::Cannot upload SARIF for $target. The target must be this pull request's head or event merge commit." >&2
    exit 1
fi

git -C "$repository" -c core.hooksPath=/dev/null worktree add --quiet --detach "$checkout" "$target"
{
    echo "checkout-path=$checkout"
    echo "ref=$ref"
    echo "sha=$target"
} >> "${GITHUB_OUTPUT:?}"
