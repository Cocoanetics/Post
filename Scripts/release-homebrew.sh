#!/bin/bash
# Writes the Homebrew formula (cocoanetics/tap/post) from
# Scripts/homebrew/post.rb.template, pointed at the signed macOS zip and the
# static Linux tarballs on the release. The whole formula comes from the
# template, so formula changes are reviewed in Post's pull requests.
# Safe to re-run: a formula that already matches is left alone.
#
# The sha256 is that of each archive on the release, downloaded here. The
# "Release binaries" workflow uploads them some minutes after the release is
# published (the macOS job also waits for approval), so this waits for all
# three: up to POST_ZIP_WAIT seconds (default 2700, 45 minutes; 0 in a dry
# run), checking every 30 seconds. For a dry run before the release has them,
# point POST_RELEASE_ZIP, POST_RELEASE_LINUX_X86_64 and
# POST_RELEASE_LINUX_AARCH64 at local files. Any that are unset fall back to
# the release, or to a placeholder sha256 if the dry run gives up waiting.

source "$(dirname "$0")/release-lib.sh"

TAP="Cocoanetics/homebrew-tap"
FORMULA="Formula/post.rb"
TEMPLATE="$(cd "$(dirname "$0")" && pwd)/homebrew/post.rb.template"
MACOS_NAME="post-$VERSION-macos.zip"
LINUX_INTEL_NAME="post-$VERSION-linux-x86_64.tar.gz"
LINUX_ARM_NAME="post-$VERSION-linux-aarch64.tar.gz"
BASE_URL="https://github.com/Cocoanetics/Post/releases/download/$TAG"
MACOS_URL="$BASE_URL/$MACOS_NAME"
LINUX_INTEL_URL="$BASE_URL/$LINUX_INTEL_NAME"
LINUX_ARM_URL="$BASE_URL/$LINUX_ARM_NAME"
NAMES=("$MACOS_NAME" "$LINUX_INTEL_NAME" "$LINUX_ARM_NAME")

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if [[ "$DRY_RUN" == 1 ]]; then
    WAIT="${POST_ZIP_WAIT:-0}"
else
    WAIT="${POST_ZIP_WAIT:-2700}"
fi
[[ "$WAIT" =~ ^[0-9]+$ ]] || { echo "POST_ZIP_WAIT must be a number of seconds" >&2; exit 64; }
INTERVAL=30
if ((WAIT % 60 == 0)); then wait_text="$((WAIT / 60)) minutes"; else wait_text="$WAIT seconds"; fi

# Local file standing in for one release asset during a dry run. Empty if unset.
local_override() { # asset name
    case "$1" in
        "$MACOS_NAME") printf '%s' "${POST_RELEASE_ZIP:-}" ;;
        "$LINUX_INTEL_NAME") printf '%s' "${POST_RELEASE_LINUX_X86_64:-}" ;;
        "$LINUX_ARM_NAME") printf '%s' "${POST_RELEASE_LINUX_AARCH64:-}" ;;
        *) echo "unknown asset $1" >&2; exit 64 ;;
    esac
}

for name in "${NAMES[@]}"; do
    override=$(local_override "$name")
    if [[ -n "$override" ]]; then
        [[ "$DRY_RUN" == 1 ]] || { echo "a POST_RELEASE_* path is only for dry runs ($name -> $override)" >&2; exit 64; }
        [[ -f "$override" ]] || { echo "$override is not a file" >&2; exit 64; }
    fi
done

# Downloads every asset that isn't overridden, once all of them are fully
# uploaded. Fails while any is still missing.
download_assets() {
    local uploaded name override
    uploaded=$(gh release view "$TAG" -R "Cocoanetics/Post" --json assets \
        --jq '.assets[] | select(.state == "uploaded") | .name' 2>/dev/null) || return 1
    for name in "${NAMES[@]}"; do
        override=$(local_override "$name")
        [[ -n "$override" ]] && continue
        grep -qxF "$name" <<<"$uploaded" || return 1
    done
    for name in "${NAMES[@]}"; do
        override=$(local_override "$name")
        [[ -n "$override" ]] && continue
        rm -f "$work/$name"
        # This function is an `until` condition, where bash turns errexit off,
        # so a failed download must be returned explicitly. Otherwise a later
        # successful download makes the whole function succeed.
        if ! gh release download "$TAG" -R "Cocoanetics/Post" --pattern "$name" --dir "$work" >/dev/null 2>&1; then
            rm -f "$work/$name"
            return 1
        fi
        [[ -s "$work/$name" ]] || return 1
    done
}

needs_release=0
for name in "${NAMES[@]}"; do
    override=$(local_override "$name")
    [[ -z "$override" ]] && needs_release=1
done

if [[ "$needs_release" == 1 ]]; then
    deadline=$((SECONDS + WAIT))
    announced=0
    until download_assets; do
        if ((SECONDS >= deadline)); then
            if [[ "$DRY_RUN" == 1 ]]; then
                echo "[dry run] not every archive is on release $TAG yet; using a placeholder sha256 for each one that is missing" >&2
                break
            fi
            cat >&2 <<EOM
Gave up after $wait_text: release $TAG is still missing one of:
    $MACOS_NAME
    $LINUX_INTEL_NAME
    $LINUX_ARM_NAME
The "Release binaries" workflow builds and uploads all three. The macOS job
waits for approval; the Linux jobs do not. Check the run:
    gh run list -R Cocoanetics/Post --workflow release-binaries.yml
If the macOS job is still queued, you can build just the zip on the release
Mac (Scripts/release-binaries.sh $VERSION). The Linux tarballs need the
workflow, or Scripts/release-linux.sh with a swift.org toolchain and the
Static Linux SDK. Then run this script again.
EOM
            exit 1
        fi
        if ((announced == 0)); then
            echo "Waiting up to $wait_text for $MACOS_NAME, $LINUX_INTEL_NAME and $LINUX_ARM_NAME on release $TAG..." >&2
            announced=1
        fi
        sleep $((deadline - SECONDS < INTERVAL ? deadline - SECONDS : INTERVAL))
    done
fi

placeholder=$(printf '0%.0s' {1..64})
sha_of() { # asset name
    local name="$1" override
    override=$(local_override "$name")
    if [[ -n "$override" ]]; then
        sha256_file "$override"
    elif [[ -s "$work/$name" ]]; then
        sha256_file "$work/$name"
    elif [[ "$DRY_RUN" == 1 ]]; then
        printf '%s' "$placeholder"
    else
        echo "error: $name was not downloaded; refusing to publish a placeholder checksum" >&2
        exit 1
    fi
}

MACOS_SHA=$(sha_of "$MACOS_NAME")
LINUX_INTEL_SHA=$(sha_of "$LINUX_INTEL_NAME")
LINUX_ARM_SHA=$(sha_of "$LINUX_ARM_NAME")
echo "$MACOS_NAME: sha256 $MACOS_SHA" >&2
echo "$LINUX_INTEL_NAME: sha256 $LINUX_INTEL_SHA" >&2
echo "$LINUX_ARM_NAME: sha256 $LINUX_ARM_SHA" >&2

# The formula downloads from the public URLs, which a draft release doesn't serve.
if [[ "$DRY_RUN" != 1 ]]; then
    for url in "$MACOS_URL" "$LINUX_INTEL_URL" "$LINUX_ARM_URL"; do
        if ! curl -fsSL --retry 3 --retry-delay 5 --range 0-0 -o /dev/null "$url"; then
            echo "$url is not publicly downloadable (is the release still a draft?)" >&2
            exit 1
        fi
    done
fi

sed \
    -e "s|@VERSION@|$VERSION|g" \
    -e "s|@MACOS_URL@|$MACOS_URL|g" \
    -e "s|@MACOS_SHA256@|$MACOS_SHA|g" \
    -e "s|@LINUX_ARM_URL@|$LINUX_ARM_URL|g" \
    -e "s|@LINUX_ARM_SHA256@|$LINUX_ARM_SHA|g" \
    -e "s|@LINUX_INTEL_URL@|$LINUX_INTEL_URL|g" \
    -e "s|@LINUX_INTEL_SHA256@|$LINUX_INTEL_SHA|g" \
    "$TEMPLATE" >"$work/post.rb"
if grep -q '@[A-Z0-9_]*@' "$work/post.rb"; then
    echo "Unfilled placeholder in $TEMPLATE:" >&2
    grep -n '@[A-Z0-9_]*@' "$work/post.rb" >&2
    exit 1
fi
if command -v ruby >/dev/null; then
    ruby -c "$work/post.rb" >/dev/null
fi

if [[ "$DRY_RUN" == 1 ]]; then
    echo "[dry run] $FORMULA for $TAG:"
    cat "$work/post.rb"
fi

# Capture the branch tip before reading the formula, and pass that same OID as
# expectedHeadOid. If the tap advances meanwhile, the mutation fails and we
# retry from a fresh snapshot instead of silently overwriting the intervening edit.
attempts=0
while true; do
    attempts=$((attempts + 1))
    head=$(branch_head "$TAP" main)
    fetch_file "$TAP" "$head" "$FORMULA" >"$work/current.rb"
    if cmp -s "$work/current.rb" "$work/post.rb"; then
        echo "$FORMULA is already up to date for $TAG"
        exit 0
    fi

    diff -u "$work/current.rb" "$work/post.rb" || true
    if [[ "$DRY_RUN" == 1 ]]; then
        commit_files "$TAP" main "$head" "post $VERSION" "$FORMULA=$work/post.rb"
        exit 0
    fi

    set +e
    commit_oid=$(commit_files "$TAP" main "$head" "post $VERSION" "$FORMULA=$work/post.rb")
    status=$?
    set -e
    if [[ $status -eq 0 ]]; then
        echo "Updated $FORMULA to $TAG (macos $MACOS_SHA, linux x86_64 $LINUX_INTEL_SHA, linux aarch64 $LINUX_ARM_SHA) at $commit_oid"
        exit 0
    fi
    if [[ $status -eq 2 && $attempts -lt 3 ]]; then
        echo "Tap main moved under us; retrying from a fresh snapshot…" >&2
        continue
    fi
    exit "$status"
done
