#!/bin/bash

# Runs the release flowdelta CLI several times per revision pair and compares the SHA-256 of its JSON output.
# Each run is a separate process with its own hash seed, so this catches output that depends on Dictionary or Set
# order, which a test inside one process cannot see. Exits 1 when any pair's outputs differ, and keeps them.
#
# Usage: scripts/check_determinism.sh [-C repository] [--runs N] <base> <target> [<base> <target>...]
# Example: scripts/check_determinism.sh 3af3d1d~1 3af3d1d c7a44c1~1 c7a44c1

set -euo pipefail

project_root=$(cd "$(dirname "$0")/.." && pwd)
repository=$project_root
runs=3

usage() {
    echo "Usage: $0 [-C repository] [--runs N] <base> <target> [<base> <target>...]" >&2
    exit 2
}

while (( $# > 0 )); do
    case "$1" in
        -C | --repository)
            (( $# >= 2 )) || usage
            repository=$2
            shift 2
            ;;
        --runs)
            (( $# >= 2 )) || usage
            runs=$2
            shift 2
            ;;
        -h | --help)
            usage
            ;;
        *)
            break
            ;;
    esac
done

if (( $# == 0 || $# % 2 != 0 )) || ! [[ "$runs" =~ ^[0-9]+$ ]] || (( runs < 2 )); then
    usage
fi

if command -v sha256sum >/dev/null 2>&1; then
    digest() { sha256sum "$1" | cut -d ' ' -f 1; }
elif command -v shasum >/dev/null 2>&1; then
    digest() { shasum -a 256 "$1" | cut -d ' ' -f 1; }
else
    echo "Neither sha256sum nor shasum is available." >&2
    exit 1
fi

cd "$project_root"
echo "Building flowdelta (release)..." >&2
swift build -c release --product flowdelta >&2
binary="$(swift build -c release --show-bin-path)/flowdelta"

temporary=${TMPDIR:-/tmp}
work=$(mktemp -d "${temporary%/}/flowdelta-determinism.XXXXXX")
keep=0
# shellcheck disable=SC2329 # The EXIT trap calls it.
cleanup() {
    if (( keep == 0 )); then
        rm -rf "$work"
    fi
}
trap cleanup EXIT

status=0
pair=0
while (( $# > 0 )); do
    base=$1
    target=$2
    shift 2
    pair=$((pair + 1))
    directory="$work/pair-$pair"
    mkdir -p "$directory"
    hashes=()
    for run in $(seq 1 "$runs"); do
        output="$directory/run-$run.json"
        "$binary" -C "$repository" --format json "$base" "$target" > "$output"
        hashes+=("$(digest "$output")")
    done
    if [[ $(printf '%s\n' "${hashes[@]}" | sort -u | wc -l | tr -d ' ') == 1 ]]; then
        echo "identical  $base $target  ${hashes[0]}  ($runs runs)"
    else
        echo "DIFFERENT  $base $target"
        for index in "${!hashes[@]}"; do
            echo "  run $((index + 1)): ${hashes[$index]}"
        done
        for run in $(seq 2 "$runs"); do
            cmp "$directory/run-1.json" "$directory/run-$run.json" || true
        done
        keep=1
        status=1
    fi
done

if (( keep == 1 )); then
    echo "Outputs kept in $work" >&2
fi
exit "$status"
