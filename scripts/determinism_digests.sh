#!/bin/bash

# Writes the SHA-256 of flowdelta's full and summary JSON for the M4 acceptance ranges (c7a44c1~1..c7a44c1 and
# 3af3d1d~1..3af3d1d) to <output>/digests.txt, one "<sha256>  <base>..<target> <detail>" line each, so the
# determinism job can compare the files written on macOS and on Linux line for line. Each JSON is written twice, by
# separate processes, and must not differ on this platform either. The summary JSON is kept beside the digests for
# diffing; the full JSON, which runs to hundreds of megabytes, is not.
#
# Usage: scripts/determinism_digests.sh <output directory>
# Environment: FLOWDELTA_BINARY (default: .build/release/flowdelta).

set -euo pipefail

if (( $# != 1 )); then
    echo "Usage: $0 <output directory>" >&2
    exit 2
fi

output=$1
project_root=$(cd "$(dirname "$0")/.." && pwd)
binary=${FLOWDELTA_BINARY:-$project_root/.build/release/flowdelta}
ranges=("c7a44c1~1 c7a44c1" "3af3d1d~1 3af3d1d")

if command -v sha256sum >/dev/null 2>&1; then
    digest() { sha256sum "$1" | cut -d ' ' -f 1; }
else
    digest() { shasum -a 256 "$1" | cut -d ' ' -f 1; }
fi

[[ -x $binary ]] || { echo "No flowdelta at $binary; build it with swift build -c release." >&2; exit 2; }
mkdir -p "$output"
: > "$output/digests.txt"
status=0

for range in "${ranges[@]}"; do
    read -r base target <<< "$range"
    for detail in full summary; do
        first="$output/$target-$detail.json"
        second="$output/$target-$detail.again.json"
        for file in "$first" "$second"; do
            "$binary" analyze -C "$project_root" --format json --json-detail "$detail" -o "$file" -- "$base" "$target"
        done
        hash=$(digest "$first")
        if [[ $(digest "$second") != "$hash" ]]; then
            echo "::error::Two runs wrote different $detail JSON for $base..$target on this platform."
            status=1
        fi
        rm -f "$second"
        if [[ $detail == full ]]; then
            rm -f "$first"
        fi
        printf '%s  %s..%s %s\n' "$hash" "$base" "$target" "$detail" >> "$output/digests.txt"
    done
done

cat "$output/digests.txt"
exit "$status"
