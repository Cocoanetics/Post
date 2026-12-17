#!/bin/bash
# Writes the Homebrew formula (cocoanetics/tap/post) from
# Scripts/homebrew/post.rb.template, pointed at the signed binary zip that
# release-binaries.sh uploaded to the release. The whole formula comes from the
# template, so formula changes are reviewed in Post's pull requests.
# Safe to re-run: a formula that already matches is left alone.
#
# The sha256 is that of the zip on the release, downloaded here. The "Release
# binaries" workflow uploads it some minutes after the release is published, so
# this waits for it: up to POST_ZIP_WAIT seconds (default 2700, 45 minutes;
# 0 in a dry run), checking every 30 seconds. For a dry run before the release
# has it, POST_RELEASE_ZIP=<local zip> hashes that file instead.

source "$(dirname "$0")/release-lib.sh"

TAP="Cocoanetics/homebrew-tap"
FORMULA="Formula/post.rb"
TEMPLATE="$(cd "$(dirname "$0")" && pwd)/homebrew/post.rb.template"
ZIP_NAME="post-$VERSION-macos.zip"
URL="https://github.com/Cocoanetics/Post/releases/download/$TAG/$ZIP_NAME"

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

# Downloads the zip once it is fully uploaded to the release (gh also reaches a
# draft release, which the public URL doesn't). Fails while it isn't there yet.
download_zip() {
    local uploaded
    uploaded=$(gh release view "$TAG" -R "Cocoanetics/Post" --json assets \
        --jq '.assets[] | select(.state == "uploaded") | .name' 2>/dev/null) || return 1
    grep -qxF "$ZIP_NAME" <<<"$uploaded" || return 1
    rm -f "$work/$ZIP_NAME"
    gh release download "$TAG" -R "Cocoanetics/Post" --pattern "$ZIP_NAME" --dir "$work" >/dev/null 2>&1
}

if [[ -n "${POST_RELEASE_ZIP:-}" ]]; then
    [[ "$DRY_RUN" == 1 ]] || { echo "POST_RELEASE_ZIP is only for dry runs" >&2; exit 64; }
    SHA=$(shasum -a 256 "$POST_RELEASE_ZIP" | cut -d' ' -f1)
else
    deadline=$((SECONDS + WAIT))
    announced=0
    until download_zip; do
        if ((SECONDS >= deadline)); then
            if [[ "$DRY_RUN" == 1 ]]; then
                echo "[dry run] $ZIP_NAME is not on release $TAG yet; using a placeholder sha256" >&2
                break
            fi
            cat >&2 <<EOM
Gave up after $wait_text: release $TAG still has no $ZIP_NAME.
The "Release binaries" workflow builds and uploads it. Check its run:
    gh run list -R Cocoanetics/Post --workflow release-binaries.yml
If it is still queued for a runner, or failed, cancel it and build on the
release Mac instead, then run this script again:
    Scripts/release-binaries.sh $VERSION
EOM
            exit 1
        fi
        if ((announced == 0)); then
            echo "Waiting up to $wait_text for $ZIP_NAME on release $TAG (uploaded by the \"Release binaries\" workflow, or Scripts/release-binaries.sh)…" >&2
            announced=1
        fi
        sleep $((deadline - SECONDS < INTERVAL ? deadline - SECONDS : INTERVAL))
    done
    if [[ -f "$work/$ZIP_NAME" ]]; then
        SHA=$(shasum -a 256 "$work/$ZIP_NAME" | cut -d' ' -f1)
        echo "$ZIP_NAME on $TAG: sha256 $SHA" >&2
    else
        SHA=$(printf '0%.0s' {1..64})
    fi
fi

# The formula downloads from the public URL, which a draft release doesn't serve.
if [[ "$DRY_RUN" != 1 ]] && ! curl -fsSL --retry 3 --retry-delay 5 --range 0-0 -o /dev/null "$URL"; then
    echo "$URL is not publicly downloadable (is the release still a draft?)" >&2
    exit 1
fi

sed -e "s|@URL@|$URL|" -e "s|@VERSION@|$VERSION|" -e "s|@SHA256@|$SHA|" "$TEMPLATE" >"$work/post.rb"
if grep -q '@[A-Z0-9]*@' "$work/post.rb"; then
    echo "Unfilled placeholder in $TEMPLATE:" >&2
    grep -n '@[A-Z0-9]*@' "$work/post.rb" >&2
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
        echo "Updated $FORMULA to $TAG ($SHA) at $commit_oid"
        exit 0
    fi
    if [[ $status -eq 2 && $attempts -lt 3 ]]; then
        echo "Tap main moved under us; retrying from a fresh snapshot…" >&2
        continue
    fi
    exit "$status"
done
