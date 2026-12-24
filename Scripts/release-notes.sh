#!/bin/bash
# Writes the SHA-256 of every Post release archive into the release notes in
# one edit. The Release binaries workflow runs this after the macOS job and
# both Linux jobs have finished, so those jobs never edit the notes together.
#
# An archive that is not on the release is left out. POST_REQUIRE_MACOS=1 and
# POST_REQUIRE_LINUX=1 (set when that job succeeded) make a missing archive a
# failure instead. A download that fails also fails this script, so a partial
# file is never hashed.

source "$(dirname "$0")/release-lib.sh"

REPO="Cocoanetics/Post"
MACOS_NAME="post-$VERSION-macos.zip"
LINUX_INTEL_NAME="post-$VERSION-linux-x86_64.tar.gz"
LINUX_ARM_NAME="post-$VERSION-linux-aarch64.tar.gz"
LINUX_INTEL_DEBUG_NAME="post-$VERSION-linux-x86_64.debug.tar.gz"
LINUX_ARM_DEBUG_NAME="post-$VERSION-linux-aarch64.debug.tar.gz"
NAMES=("$MACOS_NAME" "$LINUX_INTEL_NAME" "$LINUX_ARM_NAME" "$LINUX_INTEL_DEBUG_NAME" "$LINUX_ARM_DEBUG_NAME")

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

uploaded=$(gh release view "$TAG" -R "$REPO" --json assets \
    --jq '.assets[] | select(.state == "uploaded") | .name')

required() { # asset name
    case "$1" in
        "$MACOS_NAME") [[ "${POST_REQUIRE_MACOS:-0}" == 1 ]] ;;
        "$LINUX_INTEL_NAME" | "$LINUX_ARM_NAME" | "$LINUX_INTEL_DEBUG_NAME" | "$LINUX_ARM_DEBUG_NAME")
            [[ "${POST_REQUIRE_LINUX:-0}" == 1 ]] ;;
        *) return 1 ;;
    esac
}

pairs=()
for name in "${NAMES[@]}"; do
    if ! grep -qxF "$name" <<<"$uploaded"; then
        if required "$name"; then
            echo "error: $name is not on release $TAG, and its build job succeeded" >&2
            exit 1
        fi
        echo "Release $TAG has no $name; leaving it out of the notes" >&2
        continue
    fi
    rm -f "$work/$name"
    if ! gh release download "$TAG" -R "$REPO" --pattern "$name" --dir "$work" >/dev/null; then
        echo "error: could not download $name from release $TAG" >&2
        rm -f "$work/$name"
        exit 1
    fi
    if [[ ! -s "$work/$name" ]]; then
        echo "error: download of $name is empty" >&2
        exit 1
    fi
    sha=$(sha256_file "$work/$name")
    pairs+=("$name" "$sha")
    echo "$name: sha256 $sha" >&2
done

if [[ ${#pairs[@]} -eq 0 ]]; then
    echo "No release archives to record"
    exit 0
fi

note_release_shas "$REPO" "$TAG" "${pairs[@]}"
