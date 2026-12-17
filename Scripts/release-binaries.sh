#!/bin/bash
# Builds the universal (arm64 + x86_64) `post` binary from the tagged tree,
# signs it with Cocoanetics' Developer ID Application certificate, zips it as
# post-<version>-macos.zip and uploads that to the GitHub release, where the
# Homebrew formula (release-homebrew.sh) installs it from. Runs before
# release-homebrew.sh.
#
# The "Release binaries" GitHub Actions workflow runs this same script when a
# release is published; running it on the release Mac is the fallback.
#
# Safe to re-run: a release that already has the zip is left alone, because a
# rebuild would change its sha256 under a formula that may already point at it.
# The upload never replaces an existing zip either, so when the workflow and a
# local run race, the first upload wins and the other run stops without
# touching the release. FORCE=1 rebuilds and replaces it; run
# release-homebrew.sh again afterwards.
#
# Environment:
#   POST_BUILD_DIR      SwiftPM scratch path (default /Volumes/SSD/SwiftPM/Post-release).
#                       Its parent folder must exist; there is no fallback to the
#                       internal disk.
#   POST_SIGN_IDENTITY  Signing identity (SHA-1 hash or full name). Default: the
#                       "Developer ID Application" identity of POST_SIGN_TEAM in the
#                       keychain search list, found with `security find-identity`.
#   POST_SIGN_TEAM      Team ID to look for (default Z7L2YCUH45, Drobnik KG/Cocoanetics).
#   POST_SIGN_KEYCHAIN  Keychain file to find the identity in and sign from, such
#                       as the temporary keychain of the GitHub Actions workflow.
#                       Default: the keychain search list.
#   NOTARIZE=1          Also notarize the zip with `xcrun notarytool`, using the
#                       keychain profile NOTARY_PROFILE (default post-notary), or
#                       an App Store Connect API key when NOTARY_KEY (path to the
#                       .p8), NOTARY_KEY_ID and NOTARY_ISSUER are set.
#   FORCE=1             Rebuild and replace a zip the release already has.
#   DRY_RUN=1           Build, sign, verify and zip, but write nothing to GitHub.
#   POST_STAGE          all (default): build, then upload. build: build, sign,
#                       verify, zip and notarize, write zip= and sha256= to
#                       $GITHUB_OUTPUT when that is set, and stop before the
#                       upload. upload: upload POST_ZIP and add its sha256 to the
#                       notes, building nothing. The workflow attests the zip
#                       between the two.
#   POST_ZIP            For POST_STAGE=upload: the zip to upload, named
#                       post-<version>-macos.zip.

source "$(dirname "$0")/release-lib.sh"

REPO="Cocoanetics/Post"
BUNDLE_ID="com.cocoanetics.post"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRATCH="${POST_BUILD_DIR:-/Volumes/SSD/SwiftPM/Post-release}"
TEAM="${POST_SIGN_TEAM:-Z7L2YCUH45}"
NOTARIZE="${NOTARIZE:-0}"
NOTARY_PROFILE="${NOTARY_PROFILE:-post-notary}"
FORCE="${FORCE:-0}"
KEYCHAIN="${POST_SIGN_KEYCHAIN:-}"
ZIP_NAME="post-$VERSION-macos.zip"

fail() { echo "error: $*" >&2; exit 1; }

STAGE="${POST_STAGE:-all}"
case "$STAGE" in
    all | build | upload) ;;
    *) fail "POST_STAGE must be all, build or upload, not '$STAGE'." ;;
esac

# Uploads $ZIP to the release and notes $SHA in the release notes.
upload_zip() {
    if [[ "$DRY_RUN" == 1 ]]; then
        echo "[dry run] would upload $ZIP_NAME to $REPO release $TAG and add its sha256 to the notes"
        return 0
    fi
    # Without --clobber, GitHub refuses a second asset of the same name, so if
    # another run (the workflow, or the release Mac) uploaded the zip while this
    # one was building, this upload fails and the release keeps the first zip and
    # its sha256. Only FORCE=1 replaces it.
    local upload_flags=()
    [[ "$FORCE" == 1 ]] && upload_flags=(--clobber)
    if ! gh release upload "$TAG" "$ZIP" -R "$REPO" ${upload_flags[@]+"${upload_flags[@]}"}; then
        if grep -qxF "$ZIP_NAME" <<<"$(gh release view "$TAG" -R "$REPO" --json assets --jq '.assets[].name')"; then
            echo "Another run uploaded $ZIP_NAME to $TAG first; keeping that one (FORCE=1 replaces it)"
            return 0
        fi
        fail "could not upload $ZIP_NAME to $TAG"
    fi

    local marker="SHA-256 of \`$ZIP_NAME\`:" body notes
    # Read the notes on their own, so a failed read aborts instead of replacing the
    # changelog with only the checksum; only grep's "no lines left" status is tolerated.
    body=$(gh release view "$TAG" -R "$REPO" --json body --jq .body)
    notes=$(grep -vF "$marker" <<<"$body" || [[ $? -eq 1 ]])
    printf '%s\n\n%s `%s`\n' "$notes" "$marker" "$SHA" | gh release edit "$TAG" -R "$REPO" --notes-file -
    echo "Uploaded $ZIP_NAME to $TAG ($SHA)"
}

# POST_STAGE=upload: upload a zip an earlier POST_STAGE=build run made.
if [[ "$STAGE" == upload ]]; then
    ZIP="${POST_ZIP:-}"
    [[ -n "$ZIP" && -f "$ZIP" ]] || fail "POST_STAGE=upload needs POST_ZIP, the zip to upload ('$ZIP' is not a file)."
    [[ "$(basename "$ZIP")" == "$ZIP_NAME" ]] || fail "POST_ZIP must be named $ZIP_NAME, not $(basename "$ZIP")."
    SHA=$(shasum -a 256 "$ZIP" | cut -d' ' -f1)
    upload_zip
    exit 0
fi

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
keychain_args=()
if [[ -n "$KEYCHAIN" ]]; then
    [[ -f "$KEYCHAIN" ]] || fail "POST_SIGN_KEYCHAIN ($KEYCHAIN) does not exist."
    keychain_args=(--keychain "$KEYCHAIN")
fi
find_identities() {
    security find-identity -v -p codesigning ${KEYCHAIN:+"$KEYCHAIN"}
}
identity="${POST_SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    identity=$(find_identities \
        | awk -v team="($TEAM)\"" '/"Developer ID Application: / && index($0, team) { print $2; exit }')
    [[ -n "$identity" ]] || fail "no valid \"Developer ID Application\" identity for team $TEAM in ${KEYCHAIN:-the keychain}. \
Install the certificate with its private key and the Developer ID intermediate certificate (see Scripts/README.md), or set POST_SIGN_IDENTITY."
fi
echo "Signing identity: $(find_identities | grep -F "$identity" | head -n1 | sed -E 's/^ *[0-9]+\) //' || echo "$identity")"

# Notarization credentials: an App Store Connect API key (CI) or a keychain profile.
if [[ "$NOTARIZE" == 1 ]]; then
    if [[ -n "${NOTARY_KEY:-}" ]]; then
        [[ -f "$NOTARY_KEY" && -n "${NOTARY_KEY_ID:-}" && -n "${NOTARY_ISSUER:-}" ]] \
            || fail "NOTARY_KEY needs an existing .p8 file, NOTARY_KEY_ID and NOTARY_ISSUER."
        notary_auth=(--key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
    else
        notary_auth=(--keychain-profile "$NOTARY_PROFILE")
    fi
fi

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
codesign --force --sign "$identity" ${keychain_args[@]+"${keychain_args[@]}"} --options runtime --timestamp --identifier "$BUNDLE_ID" "$binary"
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
    result=$(xcrun notarytool submit "$ZIP" "${notary_auth[@]}" --wait --output-format json)
    echo "$result"
    status=$(jq -r .status <<<"$result")
    if [[ "$status" != "Accepted" ]]; then
        id=$(jq -r .id <<<"$result")
        xcrun notarytool log "$id" "${notary_auth[@]}" >&2 || true
        fail "notarization ended with status $status"
    fi
fi

echo "$ZIP"
echo "sha256: $SHA"

if [[ "$STAGE" == build ]]; then
    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        {
            echo "zip=$ZIP"
            echo "sha256=$SHA"
        } >>"$GITHUB_OUTPUT"
    fi
    echo "Built $ZIP_NAME; not uploading it (POST_STAGE=build)"
    exit 0
fi

# 7. Upload and note the sha256 in the release notes.
upload_zip
