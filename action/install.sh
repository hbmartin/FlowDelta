#!/bin/bash

# Installs flowdelta for the FlowDelta action: a release binary checked against the release's SHA256SUMS (and, when
# asked, its build provenance attestation), or a release build of the action's own source. Without a version, it
# installs the release of the action's own source (FlowDeltaVersion.swift), so the scripts and the binary match;
# `latest` only when asked. Writes `binary=<path>` to GITHUB_OUTPUT and adds its directory to GITHUB_PATH. Written for
# bash 3.2, which macOS runners may use.
#
# Environment: FLOWDELTA_VERSION (empty, latest, 0.4.0 or v0.4.0), FLOWDELTA_BUILD_FROM_SOURCE (true or false),
# FLOWDELTA_VERIFY_ATTESTATION (true or false), FLOWDELTA_ACTION_REPOSITORY (the action's repository, empty for
# `uses: ./`), FLOWDELTA_REPOSITORY (the workflow's repository), GH_TOKEN, RUNNER_TEMP, GITHUB_ACTION_PATH,
# GITHUB_OUTPUT and GITHUB_PATH.

set -euo pipefail

# shellcheck source=action/inputs.sh
. "$(dirname "${BASH_SOURCE[0]}")/inputs.sh"

fail() {
    echo "::error::$*" >&2
    exit 1
}

: "${RUNNER_TEMP:?}" "${GITHUB_OUTPUT:?}"

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d ' ' -f 1
    else
        shasum -a 256 "$1" | cut -d ' ' -f 1
    fi
}

# The Swift version `swift` reports, such as 6.2, or nothing when there is no Swift.
swift_version() {
    swift --version 2>/dev/null | sed -n 's/.*Swift version \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -n 1
}

# Whether version $1 (major.minor) is at least 6.2, the package's tools version.
supports_package() {
    local major=${1%%.*} minor=${1#*.}
    [[ -n $1 ]] && { (( major > 6 )) || { (( major == 6 )) && (( minor >= 2 )); }; }
}

build_from_source() {
    local source_root=${GITHUB_ACTION_PATH:?}
    local scratch="$RUNNER_TEMP/flowdelta-build"
    if [[ $(uname -s) == Darwin && -z ${DEVELOPER_DIR:-} ]] && ! supports_package "$(swift_version)"; then
        # The default Xcode may predate Swift 6.2; use the newest Xcode 26 the runner has, for this build only.
        local xcode
        xcode=$(find /Applications -maxdepth 1 -name 'Xcode_26*.app' 2>/dev/null | sort | tail -n 1)
        if [[ -n $xcode ]]; then
            export DEVELOPER_DIR="$xcode/Contents/Developer"
            echo "Building with $xcode"
        fi
    fi
    supports_package "$(swift_version)" || fail "Building FlowDelta needs Swift 6.2 or later; found '$(swift_version)'."
    echo "Building flowdelta from $source_root with Swift $(swift_version)"
    swift build -c release --product flowdelta --package-path "$source_root" --scratch-path "$scratch"
    binary="$(swift build -c release --package-path "$source_root" --scratch-path "$scratch" --show-bin-path)/flowdelta"
}

# The version of the action's own source: FlowDeltaVersion.current.
source_version() {
    local file="${GITHUB_ACTION_PATH:?}/Sources/FlowDeltaCore/FlowDeltaVersion.swift"
    [[ -f $file ]] || fail "The action's source has no $file; set version."
    sed -n 's/.*static let current = "\([^"]*\)".*/\1/p' "$file" | head -n 1
}

# The release tag to install: v-prefixed, or `latest`.
release_tag() {
    local version=${FLOWDELTA_VERSION:-}
    if [[ -z $version ]]; then
        version=$(source_version)
        if [[ $version == *-dev* ]]; then
            fail "This action's source is the development version $version, which has no release. Set version" \
                "to a release (or latest), or set build-from-source: true."
        fi
    fi
    if [[ $version == latest ]]; then
        echo latest
    elif is_release "$version"; then
        echo "v${version#v}"
    else
        fail "version must be latest or a release such as 0.4.0, not '$version'."
    fi
}

install_release() {
    local asset
    case "$(uname -s)-$(uname -m)" in
        Linux-x86_64) asset=flowdelta-linux-x86_64.tar.gz ;;
        Linux-aarch64 | Linux-arm64) asset=flowdelta-linux-aarch64.tar.gz ;;
        Darwin-arm64) asset=flowdelta-macos-arm64.tar.gz ;;
        *) fail "FlowDelta releases have no binary for $(uname -s) $(uname -m); set build-from-source: true." ;;
    esac
    local repository=${FLOWDELTA_ACTION_REPOSITORY:-${FLOWDELTA_REPOSITORY:-}}
    [[ $repository =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || fail "Cannot tell which repository to download from."
    local tag
    tag=$(release_tag)
    local directory="$RUNNER_TEMP/flowdelta-release"
    rm -rf "$directory"
    mkdir -p "$directory/bin"
    echo "Downloading $asset from $repository release $tag"
    if command -v gh >/dev/null 2>&1 && [[ -n ${GH_TOKEN:-} ]]; then
        local selector=()
        [[ $tag == latest ]] || selector=("$tag")
        gh release download ${selector[@]+"${selector[@]}"} --repo "$repository" --dir "$directory" \
            --pattern "$asset" --pattern SHA256SUMS
    else
        local base="https://github.com/$repository/releases/download/$tag"
        [[ $tag == latest ]] && base="https://github.com/$repository/releases/latest/download"
        for name in "$asset" SHA256SUMS; do
            curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
                --output "$directory/$name" "$base/$name"
        done
    fi
    local expected actual
    expected=$(awk -v name="$asset" '$2 == name || $2 == "*" name { print $1; exit }' "$directory/SHA256SUMS")
    [[ $expected =~ ^[0-9a-f]{64}$ ]] || fail "The release's SHA256SUMS has no checksum for $asset."
    actual=$(sha256 "$directory/$asset")
    [[ $actual == "$expected" ]] || fail "$asset does not match SHA256SUMS: expected $expected, got $actual."
    echo "$asset matches SHA256SUMS ($actual)"
    case "${FLOWDELTA_VERIFY_ATTESTATION:-false}" in
        true)
            command -v gh >/dev/null 2>&1 || fail "verify-attestation needs the GitHub CLI (gh)."
            gh attestation verify "$directory/$asset" --repo "$repository" \
                || fail "$asset has no valid build provenance attestation from $repository."
            echo "$asset has a valid build provenance attestation from $repository"
            ;;
        false) ;;
        *) fail "verify-attestation must be true or false, not '${FLOWDELTA_VERIFY_ATTESTATION}'." ;;
    esac
    tar -xzf "$directory/$asset" -C "$directory/bin" flowdelta
    binary="$directory/bin/flowdelta"
    if [[ $tag != latest ]]; then
        local reported
        reported=$("$binary" --version)
        [[ $reported == "${tag#v}" ]] || fail "The $tag release's flowdelta reports version $reported."
    fi
}

binary=
case "${FLOWDELTA_BUILD_FROM_SOURCE:-false}" in
    true) build_from_source ;;
    false) install_release ;;
    *) fail "build-from-source must be true or false, not '${FLOWDELTA_BUILD_FROM_SOURCE}'." ;;
esac

[[ -x $binary ]] || fail "No flowdelta binary at $binary."
echo "flowdelta $("$binary" --version) at $binary"
echo "binary=$binary" >> "$GITHUB_OUTPUT"
if [[ -n ${GITHUB_PATH:-} ]]; then
    dirname "$binary" >> "$GITHUB_PATH"
fi
