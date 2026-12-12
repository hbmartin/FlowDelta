#!/bin/bash

# What the FlowDelta action accepts for its inputs, sourced by validate.sh, which checks every input before anything
# runs, and by the scripts that use them, which check again. Each predicate succeeds for a valid value. Written for
# bash 3.2.

# Splits a list separated by commas, spaces or line breaks into words, one per line.
words() {
    printf '%s\n' "$1" | tr ',\t' '  ' | tr ' ' '\n' | sed '/^$/d'
}

# The file format $1 is written to; fails for an unknown format.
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

# A `fail-on` condition.
is_condition() {
    case "$1" in
        added | removed | modified | affected | behavioral | tangled | any) ;;
        *) return 1 ;;
    esac
}

# A boolean input: true, or false, which an empty value also means.
is_boolean() {
    [[ -z $1 || $1 == true || $1 == false ]]
}

# A `json-detail`: full, or summary, which an empty value also means.
is_json_detail() {
    [[ -z $1 || $1 == full || $1 == summary ]]
}

# A release, such as 0.4.0 or v0.4.0.
is_release() {
    [[ $1 =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.]+)?$ ]]
}

# A `version`: a release, latest, or empty for the release of the action's own source.
is_version() {
    [[ -z $1 || $1 == latest ]] || is_release "$1"
}

# A revision that cannot pass for an option or split into two: no leading dash and no whitespace.
is_revision() {
    [[ $1 != -* && $1 != *[[:space:]]* ]]
}

# A full commit object ID.
is_commit_id() {
    [[ $1 =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]
}

# A GitHub login, or an app's bot login such as github-actions[bot]. comment.sh's jq filter names it, so it must be
# exactly this.
is_login() {
    [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}(\[bot\])?$ ]]
}

# A path flowdelta takes as an option's value: not empty and no leading dash, so it cannot pass for an option.
is_path() {
    [[ -n $1 && $1 != -* ]]
}

# A `scip-root`: empty, or a path without whitespace.
is_scip_root() {
    [[ -z $1 ]] || { is_path "$1" && [[ $1 != *[[:space:]]* ]]; }
}

# A `comment-key`: empty, or up to 64 letters, digits, dots, dashes and underscores.
is_comment_key() {
    [[ -z $1 || $1 =~ ^[A-Za-z0-9._-]{1,64}$ ]]
}
