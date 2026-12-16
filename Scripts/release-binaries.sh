#!/bin/bash
# Builds the universal (arm64 + x86_64) `post` binary from the tagged tree,
# signs it with Cocoanetics' Developer ID Application certificate, zips it as
# post-<version>-macos.zip and uploads that to the GitHub release, where the
# Homebrew formula (release-homebrew.sh) installs it from. Runs before
# release-homebrew.sh.
#
# Safe to re-run: a release that already has the zip is left alone, because a
# rebuild would change its sha256 under a formula that may already point at it.
# FORCE=1 rebuilds and replaces it; run release-homebrew.sh again afterwards.
#
# Environment:
#   POST_BUILD_DIR      SwiftPM scratch path (default /Volumes/SSD/SwiftPM/Post-release).
#                       Its parent folder must exist; there is no fallback to the
#                       internal disk.
#   POST_SIGN_IDENTITY  Signing identity (SHA-1 hash or full name). Default: the
#                       "Developer ID Application" identity of POST_SIGN_TEAM in the
#                       keychain search list, found with `security find-identity`.
#   POST_SIGN_TEAM      Team ID to look for (default Z7L2YCUH45, Drobnik KG/Cocoanetics).
#   NOTARIZE=1          Also notarize the zip with `xcrun notarytool`, using the
#                       keychain profile NOTARY_PROFILE (default post-notary).
#   FORCE=1             Rebuild and replace a zip the release already has.
#   DRY_RUN=1           Build, sign, verify and zip, but write nothing to GitHub.

source "$(dirname "$0")/release-lib.sh"

REPO="Cocoanetics/Post"
BUNDLE_ID="com.cocoanetics.post"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRATCH="${POST_BUILD_DIR:-/Volumes/SSD/SwiftPM/Post-release}"
TEAM="${POST_SIGN_TEAM:-Z7L2YCUH45}"
NOTARIZE="${NOTARIZE:-0}"
NOTARY_PROFILE="${NOTARY_PROFILE:-post-notary}"
FORCE="${FORCE:-0}"
ZIP_NAME="post-$VERSION-macos.zip"

fail() { echo "error: $*" >&2; exit 1; }

# The build output must not land on the internal disk: insist that the scratch
# path's parent exists (for the default, that the SSD is mounted).
scratch_parent="$(dirname "$SCRATCH")"
if [[ ! -d "$scratch_parent" ]]; then
    if [[ -z "${POST_BUILD_DIR:-}" ]]; then
        fail "$scratch_parent does not exist (is /Volumes/SSD mounted?). Mount it, or set POST_BUILD_DIR to a scratch path whose parent folder exists."
    fi
    fail "the parent of POST_BUILD_DIR ($scratch_parent) does not exist."
fi
DIST="$SCRATCH/dist/$VERSION"
ZIP="$DIST/$ZIP_NAME"

# 1. Is there anything to do?
release_assets=""
if release_assets=$(gh release view "$TAG" -R "$REPO" --json assets --jq '.assets[].name' 2>/dev/null); then
    if grep -qxF "$ZIP_NAME" <<<"$release_assets" && [[ "$FORCE" != 1 ]]; then
        echo "Release $TAG already has $ZIP_NAME (FORCE=1 replaces it)"
        exit 0
    fi
elif [[ "$DRY_RUN" != 1 ]]; then
    fail "there is no GitHub release $TAG in $REPO to upload to."
else
    echo "[dry run] no GitHub release $TAG in $REPO yet; building anyway"
fi

# 2. Find the signing identity before spending minutes on the build.
identity="${POST_SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    identity=$(security find-identity -v -p codesigning \
        | awk -v team="($TEAM)\"" '/"Developer ID Application: / && index($0, team) { print $2; exit }')
    [[ -n "$identity" ]] || fail "no valid \"Developer ID Application\" identity for team $TEAM in the keychain. \
Install the certificate with its private key (see Scripts/README.md), or set POST_SIGN_IDENTITY."
fi
echo "Signing identity: $(security find-identity -v -p codesigning | grep -F "$identity" | head -n1 | sed -E 's/^ *[0-9]+\) //' || echo "$identity")"

# 3. Build. The version plugin reads .version before `git describe`; pin it to
# the release version so the binary reports exactly that, and restore the tree after.
version_file="$ROOT/.version"
version_backup=""
if [[ -e "$version_file" ]]; then
    version_backup=$(mktemp)
    cp "$version_file" "$version_backup"
fi
restore_version() {
    if [[ -n "$version_backup" ]]; then
        mv "$version_backup" "$version_file"
    else
        rm -f "$version_file"
    fi
}
trap restore_version EXIT
printf '%s' "$VERSION" >"$version_file"

swift --version 2>&1 | "$ROOT/Scripts/check-swift-version.sh" 6.4
build=(swift build --package-path "$ROOT" -c release --arch arm64 --arch x86_64 --scratch-path "$SCRATCH")
"${build[@]}"
bin_dir=$("${build[@]}" --show-bin-path)
built="$bin_dir/post"
[[ -x "$built" ]] || fail "the build produced no $built"

rm -rf "$DIST"
mkdir -p "$DIST/stage"
cp "$built" "$DIST/stage/post"
binary="$DIST/stage/post"

archs=$(lipo -archs "$binary")
[[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]] || fail "expected a universal binary, got: $archs"

reported=$("$binary" --version)
[[ "$reported" == "$VERSION" ]] || fail "the binary reports version '$reported', expected '$VERSION'"

# 4. Sign and check the signature. The designated requirement must name the
# identifier and the team (stable across releases), never a cdhash, or Keychain
# items would stop trusting the binary after the next update.
codesign --force --sign "$identity" --options runtime --timestamp --identifier "$BUNDLE_ID" "$binary"
codesign --verify --strict --verbose=2 "$binary"
details=$(codesign -dv "$binary" 2>&1)
echo "$details"
grep -qx "TeamIdentifier=$TEAM" <<<"$details" || [[ -n "${POST_SIGN_IDENTITY:-}" ]] \
    || fail "the signature's TeamIdentifier is not $TEAM"
grep -q "flags=.*runtime" <<<"$details" || fail "the signature lacks the hardened runtime"
requirement=$(codesign -d -r- "$binary" 2>&1 | sed -n 's/^designated => //p')
echo "Designated requirement: $requirement"
[[ "$requirement" == *"identifier \"$BUNDLE_ID\""* ]] || fail "the designated requirement does not name $BUNDLE_ID"
[[ "$requirement" == *"certificate leaf[subject.OU]"* ]] || fail "the designated requirement does not name a team"
[[ "$requirement" != *cdhash* ]] || fail "the designated requirement pins a cdhash"

# 5. Zip: one file, `post`, at the top level; no extended attributes.
(cd "$DIST/stage" && zip -X -q "$ZIP" post)
SHA=$(shasum -a 256 "$ZIP" | cut -d' ' -f1)

# 6. Notarize, only when asked. Homebrew installs aren't quarantined, so the
# signature is what matters for the Keychain; notarization helps direct downloads.
if [[ "$NOTARIZE" == 1 ]]; then
    result=$(xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json)
    echo "$result"
    status=$(jq -r .status <<<"$result")
    if [[ "$status" != "Accepted" ]]; then
        id=$(jq -r .id <<<"$result")
        xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
        fail "notarization ended with status $status"
    fi
fi

echo "$ZIP"
echo "sha256: $SHA"

# 7. Upload and note the sha256 in the release notes.
if [[ "$DRY_RUN" == 1 ]]; then
    echo "[dry run] would upload $ZIP_NAME to $REPO release $TAG and add its sha256 to the notes"
    exit 0
fi
gh release upload "$TAG" "$ZIP" -R "$REPO" --clobber

marker="SHA-256 of \`$ZIP_NAME\`:"
# Read the notes on their own, so a failed read aborts instead of replacing the
# changelog with only the checksum; only grep's "no lines left" status is tolerated.
body=$(gh release view "$TAG" -R "$REPO" --json body --jq .body)
notes=$(grep -vF "$marker" <<<"$body" || [[ $? -eq 1 ]])
printf '%s\n\n%s `%s`\n' "$notes" "$marker" "$SHA" | gh release edit "$TAG" -R "$REPO" --notes-file -
echo "Uploaded $ZIP_NAME to $TAG ($SHA)"
