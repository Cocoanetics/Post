#!/bin/bash
# Writes the Homebrew formula (cocoanetics/tap/post) from
# Scripts/homebrew/post.rb.template, pointed at the signed binary zip that
# release-binaries.sh uploaded to the release. The whole formula comes from the
# template, so formula changes are reviewed in Post's pull requests.
# Safe to re-run: a formula that already matches is left alone.
#
# The sha256 is that of the zip on the release, downloaded here. For a dry run
# before the release has it, POST_RELEASE_ZIP=<local zip> hashes that file instead.

source "$(dirname "$0")/release-lib.sh"

TAP="Cocoanetics/homebrew-tap"
FORMULA="Formula/post.rb"
TEMPLATE="$(cd "$(dirname "$0")" && pwd)/homebrew/post.rb.template"
ZIP_NAME="post-$VERSION-macos.zip"
URL="https://github.com/Cocoanetics/Post/releases/download/$TAG/$ZIP_NAME"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if [[ -n "${POST_RELEASE_ZIP:-}" ]]; then
    [[ "$DRY_RUN" == 1 ]] || { echo "POST_RELEASE_ZIP is only for dry runs" >&2; exit 64; }
    SHA=$(shasum -a 256 "$POST_RELEASE_ZIP" | cut -d' ' -f1)
elif curl -fsSL --retry 5 --retry-delay 5 -o "$work/$ZIP_NAME" "$URL"; then
    SHA=$(shasum -a 256 "$work/$ZIP_NAME" | cut -d' ' -f1)
elif [[ "$DRY_RUN" == 1 ]]; then
    echo "[dry run] $URL is not available yet; using a placeholder sha256" >&2
    SHA=$(printf '0%.0s' {1..64})
else
    echo "Could not download $URL; run Scripts/release-binaries.sh first" >&2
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
