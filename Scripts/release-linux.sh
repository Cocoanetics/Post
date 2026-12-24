#!/bin/bash
# Builds a fully static Linux `post` for one architecture with the Swift
# Static Linux SDK (musl), packs post-<version>-linux-<arch>.tar.gz with `post`
# and a `postd` symlink, and uploads it to the GitHub release.
#
# That `post` is stripped. The debug info and symbol table of the same build go
# into post-<version>-linux-<arch>.debug.tar.gz as post.debug, the file `post`
# names in its .gnu_debuglink section. With it, lldb, gdb and llvm-symbolizer
# turn the addresses of a crash back into functions and source lines.
#
# The Release binaries workflow runs this for x86_64 and aarch64 when a release
# is published. It does not sign with a Developer ID and it does not use the
# `release` environment's secrets. The workflow attests both tarballs between
# POST_STAGE=build and POST_STAGE=upload, the same way it attests the macOS zip,
# and with POST_SKIP_NOTES=1 so Scripts/release-notes.sh can record every
# checksum in one later edit.
# Scripts/release-binaries.sh stays the macOS-only fallback.
#
# Safe to re-run: a release that already has the tarball is left alone, because
# a rebuild would change its sha256 under a formula that may already point at
# it. The upload never replaces an existing tarball either. FORCE=1 rebuilds
# and replaces both tarballs; run release-homebrew.sh again afterwards.
#
# Environment:
#   POST_LINUX_ARCH     x86_64 or aarch64. Required.
#   POST_SWIFT_SDK      Swift SDK id (default <arch>-swift-linux-musl).
#   POST_STATIC_SDK_URL Bundle URL, used when the SDK for this compiler is not
#                       installed yet. The archive name has to be this
#                       compiler's Static Linux SDK (swift-<tag>_static-linux-…).
#                       An older bundle in the same directory does not count.
#   POST_STATIC_SDK_CHECKSUM
#                       sha256 of that bundle. Required together with the URL.
#   POST_SWIFT_SDKS_PATH  Directory swift sdk install / swift build should use.
#   POST_CACHE_PATH     SwiftPM cache directory.
#   POST_BUILD_DIR      Scratch path (default $TMPDIR/post-linux-release).
#   POST_DIST           Directory the tarballs are written to (default
#                       $POST_BUILD_DIR/dist).
#   POST_STAGE          all (default), build, or upload. build stops before the
#                       upload and writes tarball=, debug_tarball= and sha256=
#                       to $GITHUB_OUTPUT when that is set. upload uploads
#                       POST_TARBALL and POST_DEBUG_TARBALL.
#   POST_TARBALL        For POST_STAGE=upload: the tarball to upload.
#   POST_DEBUG_TARBALL  For POST_STAGE=upload: the debug tarball of that build.
#   POST_SKIP_NOTES=1   Upload without editing the release notes. The workflow
#                       sets this; Scripts/release-notes.sh writes every
#                       checksum afterwards, in one edit.
#   POST_SKIP_RELEASE_CHECK=1
#                       Build even without asking GitHub whether the asset is
#                       already there (the workflow checks on the host, then
#                       builds inside a container that has no `gh`).
#   FORCE=1             Rebuild and replace the tarballs the release already has.
#   DRY_RUN=1           Build and pack, but write nothing to GitHub.
#
# The Static Linux SDK needs a swift.org toolchain of the same Swift version
# (6.4), not the toolchain shipped with Xcode.

source "$(dirname "$0")/release-lib.sh"

REPO="Cocoanetics/Post"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARCH="${POST_LINUX_ARCH:-}"
SDK="${POST_SWIFT_SDK:-${ARCH}-swift-linux-musl}"
SCRATCH="${POST_BUILD_DIR:-${TMPDIR:-/tmp}/post-linux-release}"
DIST="${POST_DIST:-$SCRATCH/dist}"
FORCE="${FORCE:-0}"
TARBALL_NAME="post-$VERSION-linux-$ARCH.tar.gz"
DEBUG_TARBALL_NAME="post-$VERSION-linux-$ARCH.debug.tar.gz"

fail() { echo "error: $*" >&2; exit 1; }

case "$ARCH" in
    x86_64) file_arch="x86-64" ;;
    aarch64) file_arch="aarch64" ;;
    *) fail "POST_LINUX_ARCH must be x86_64 or aarch64, not '${ARCH:-}'." ;;
esac

STAGE="${POST_STAGE:-all}"
case "$STAGE" in
    all | build | upload) ;;
    *) fail "POST_STAGE must be all, build or upload, not '$STAGE'." ;;
esac

# Uploads $DEBUG_TARBALL and $TARBALL to the release. A local run also notes
# their checksums. The workflow sets POST_SKIP_NOTES=1 and lets the single notes
# job write every checksum.
#
# The debug tarball goes first. Once a release has the tarball, a re-run builds
# nothing, so debug info that failed to upload after it would be lost for good:
# a rebuild is a different binary, which other debug info doesn't describe.
upload_tarballs() {
    if [[ "$DRY_RUN" == 1 ]]; then
        echo "[dry run] would upload $DEBUG_TARBALL_NAME and $TARBALL_NAME to $REPO release $TAG"
        return 0
    fi
    local uploaded
    uploaded=$(gh release view "$TAG" -R "$REPO" --json assets --jq '.assets[].name') \
        || fail "could not list what release $TAG already has"
    if [[ "$FORCE" != 1 ]] && grep -qxF "$TARBALL_NAME" <<<"$uploaded"; then
        echo "Another run uploaded $TARBALL_NAME to $TAG first; keeping that one (FORCE=1 replaces it)"
        return 0
    fi
    # Replace a debug tarball that is there without its tarball: a run that
    # stopped between the two uploads left it, and nobody can get its binary.
    gh release upload "$TAG" "$DEBUG_TARBALL" -R "$REPO" --clobber \
        || fail "could not upload $DEBUG_TARBALL_NAME to $TAG"
    # Without --clobber, GitHub refuses a second asset of the same name, so if
    # another run uploaded the tarball since the check above, this upload fails
    # and the release keeps the first tarball and its sha256.
    local upload_flags=()
    [[ "$FORCE" == 1 ]] && upload_flags=(--clobber)
    if ! gh release upload "$TAG" "$TARBALL" -R "$REPO" ${upload_flags[@]+"${upload_flags[@]}"}; then
        if grep -qxF "$TARBALL_NAME" <<<"$(gh release view "$TAG" -R "$REPO" --json assets --jq '.assets[].name')"; then
            fail "another run uploaded $TARBALL_NAME to $TAG at the same time. The release keeps that one, but $DEBUG_TARBALL_NAME there may belong to this build instead. FORCE=1 replaces both."
        fi
        fail "could not upload $TARBALL_NAME to $TAG"
    fi
    if [[ "${POST_SKIP_NOTES:-0}" == 1 ]]; then
        echo "Uploaded $TARBALL_NAME ($SHA) and $DEBUG_TARBALL_NAME ($DEBUG_SHA) to $TAG; checksums are recorded by the notes job"
        return 0
    fi
    note_release_shas "$REPO" "$TAG" "$TARBALL_NAME" "$SHA" "$DEBUG_TARBALL_NAME" "$DEBUG_SHA"
    echo "Uploaded $TARBALL_NAME ($SHA) and $DEBUG_TARBALL_NAME ($DEBUG_SHA) to $TAG"
}

if [[ "$STAGE" == upload ]]; then
    TARBALL="${POST_TARBALL:-}"
    DEBUG_TARBALL="${POST_DEBUG_TARBALL:-}"
    [[ -n "$TARBALL" && -f "$TARBALL" ]] || fail "POST_STAGE=upload needs POST_TARBALL, the archive to upload ('$TARBALL' is not a file)."
    [[ "$(basename "$TARBALL")" == "$TARBALL_NAME" ]] || fail "POST_TARBALL must be named $TARBALL_NAME, not $(basename "$TARBALL")."
    [[ -n "$DEBUG_TARBALL" && -f "$DEBUG_TARBALL" ]] || fail "POST_STAGE=upload needs POST_DEBUG_TARBALL, the debug info of that build ('$DEBUG_TARBALL' is not a file)."
    [[ "$(basename "$DEBUG_TARBALL")" == "$DEBUG_TARBALL_NAME" ]] || fail "POST_DEBUG_TARBALL must be named $DEBUG_TARBALL_NAME, not $(basename "$DEBUG_TARBALL")."
    SHA=$(sha256_file "$TARBALL")
    DEBUG_SHA=$(sha256_file "$DEBUG_TARBALL")
    upload_tarballs
    exit 0
fi

if [[ "${POST_SKIP_RELEASE_CHECK:-0}" != 1 ]]; then
    release_assets=""
    if release_assets=$(gh release view "$TAG" -R "$REPO" --json assets --jq '.assets[].name' 2>/dev/null); then
        if grep -qxF "$TARBALL_NAME" <<<"$release_assets" && [[ "$FORCE" != 1 ]]; then
            echo "Release $TAG already has $TARBALL_NAME (FORCE=1 replaces it)"
            exit 0
        fi
    elif [[ "$DRY_RUN" != 1 ]]; then
        fail "there is no GitHub release $TAG in $REPO to upload to."
    else
        echo "[dry run] no GitHub release $TAG in $REPO yet; building anyway"
    fi
fi

umask 022
mkdir -p "$SCRATCH" "$DIST" "${HOME:-/tmp}"
[[ -n "${POST_SWIFT_SDKS_PATH:-}" ]] && mkdir -p "$POST_SWIFT_SDKS_PATH"
[[ -n "${POST_CACHE_PATH:-}" ]] && mkdir -p "$POST_CACHE_PATH"
TARBALL="$DIST/$TARBALL_NAME"
DEBUG_TARBALL="$DIST/$DEBUG_TARBALL_NAME"

# The version plugin reads .version before `git describe`. Pin it to the
# release version so the binary reports exactly that, and restore the tree after.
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

# A container running as root sees a workspace owned by the runner as dubious.
# Set this for child processes only; don't write the caller's gitconfig.
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0=safe.directory
export GIT_CONFIG_VALUE_0="$ROOT"

swift_version_out=$(swift --version 2>&1 || true)
printf '%s\n' "$swift_version_out" | "$ROOT/Scripts/check-swift-version.sh" 6.4
if [[ "$swift_version_out" == *"swiftlang-"* ]]; then
    fail "the Static Linux SDK needs a swift.org toolchain, and this swift is Apple's (Xcode). Install Swift 6.4 from swift.org, or let the Release binaries workflow build the Linux archives."
fi

sdk_args=()
[[ -n "${POST_SWIFT_SDKS_PATH:-}" ]] && sdk_args+=(--swift-sdks-path "$POST_SWIFT_SDKS_PATH")
# `swift sdk list` prints artifact ids (swift-6.4.2-RELEASE_static-linux-0.1.0),
# not the target triples `--swift-sdk` accepts (x86_64-swift-linux-musl). The
# Static Linux SDK is locked to the compiler, so an older bundle whose name
# merely contains `_static-linux-` does not count: `swift build --swift-sdk`
# would use it, or refuse to choose, instead of the bundle this compiler needs.
compiler_tag=$(swiftc -print-target-info 2>/dev/null | sed -n 's/.*"swiftCompilerTag"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
if [[ -z "$compiler_tag" ]]; then
    compiler_tag=$(printf '%s\n' "$swift_version_out" | sed -n 's/.*(\(swift-[^)]*\)).*/\1/p')
fi
[[ -n "$compiler_tag" ]] || fail "could not read this compiler's swiftCompilerTag from \`swiftc -print-target-info\`."

# llvm-objcopy splits the debug info off the binary. swift.org's Linux and macOS
# toolchains both ship it next to swiftc, and it handles either architecture.
# GNU objcopy knows only the host's and doesn't exist on macOS. A macOS
# toolchain isn't on PATH, so start from its runtime folder, <toolchain>/usr/lib/swift.
runtime_path=$(swiftc -print-target-info 2>/dev/null | sed -n 's/.*"runtimeResourcePath"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
objcopy="${runtime_path%/lib/swift}/bin/llvm-objcopy"
[[ -x "$objcopy" ]] || fail "this toolchain has no $objcopy, which splits the debug info off the binary."

# Artifact id `swift sdk list` prints for a Static Linux SDK archive URL.
bundle_id_from_url() {
    local base
    base=$(basename -- "$1")
    base=${base%.tar.gz}
    base=${base%.tgz}
    base=${base%.zip}
    base=${base%.artifactbundle}
    printf '%s' "$base"
}

WANTED_SDK_ID=""
if [[ "$SDK" == *-swift-linux-musl && -n "${POST_STATIC_SDK_URL:-}" ]]; then
    WANTED_SDK_ID=$(bundle_id_from_url "$POST_STATIC_SDK_URL")
    [[ "$WANTED_SDK_ID" == "${compiler_tag}_static-linux-"* ]] \
        || fail "POST_STATIC_SDK_URL is '$WANTED_SDK_ID', which is not the Static Linux SDK for this compiler ($compiler_tag)."
fi

sdk_installed() {
    local installed line
    local -a matches=()
    installed=$(swift sdk list ${sdk_args[@]+"${sdk_args[@]}"} 2>/dev/null) || return 1
    if [[ -n "${WANTED_SDK_ID:-}" ]]; then
        if grep -qxF "$WANTED_SDK_ID" <<<"$installed"; then
            return 0
        fi
        return 1
    fi
    if [[ "$SDK" != *-swift-linux-musl ]]; then
        if grep -qxF "$SDK" <<<"$installed"; then
            return 0
        fi
        return 1
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == "${compiler_tag}_static-linux-"* ]] && matches+=("$line")
    done <<< "$installed"
    if [[ ${#matches[@]} -eq 0 ]]; then
        return 1
    fi
    if [[ ${#matches[@]} -gt 1 ]]; then
        fail "more than one Static Linux SDK matches this compiler ($compiler_tag): ${matches[*]}. Set POST_STATIC_SDK_URL to the bundle this release should use."
    fi
    WANTED_SDK_ID=${matches[0]}
    return 0
}
if ! sdk_installed; then
    [[ -n "${POST_STATIC_SDK_URL:-}" && -n "${POST_STATIC_SDK_CHECKSUM:-}" ]] \
        || fail "Swift SDK $SDK is not installed. Set POST_STATIC_SDK_URL and POST_STATIC_SDK_CHECKSUM (see Scripts/README.md), or install it with \`swift sdk install\`."
    swift sdk install ${sdk_args[@]+"${sdk_args[@]}"} "$POST_STATIC_SDK_URL" --checksum "$POST_STATIC_SDK_CHECKSUM"
fi
sdk_installed || fail "Swift SDK $SDK is still not available after install."

# XMLKit finds libxml2 through pkg-config. Unpointed, that answers with the
# build host's glibc headers (/usr/include/libxml2, built with ICU), which the
# musl cross build cannot use. The Static Linux SDK ships its own libxml2; its
# .pc file names the prefix it was built at, so write a copy with the SDK's
# real path and put only that directory on PKG_CONFIG_PATH.
if [[ "$SDK" == *-swift-linux-musl ]]; then
    sdk_roots=${POST_SWIFT_SDKS_PATH:-$HOME/.swiftpm/swift-sdks}
    [[ -d "$sdk_roots" ]] || fail "Swift SDK directory $sdk_roots does not exist."
    sdk_roots=$(cd "$sdk_roots" && pwd)
    [[ -n "${WANTED_SDK_ID:-}" ]] || fail "no Static Linux SDK was selected for $compiler_tag."
    if [[ -d "$sdk_roots/${WANTED_SDK_ID}.artifactbundle" ]]; then
        bundle_dir="$sdk_roots/${WANTED_SDK_ID}.artifactbundle"
    elif [[ -d "$sdk_roots/$WANTED_SDK_ID" ]]; then
        bundle_dir="$sdk_roots/$WANTED_SDK_ID"
    else
        fail "Swift SDK $WANTED_SDK_ID is listed but its bundle is not under $sdk_roots."
    fi
    # Read every match. `find | head -1` under `set -o pipefail` is SIGPIPE
    # (status 141) when find still has another path to write, and when the
    # pipe happens to drain first, head keeps whichever directory readdir
    # returned. Either way the sysroot can be a different bundle from the
    # one `swift build --swift-sdk` compiles against.
    sysroots=()
    while IFS= read -r path || [[ -n "$path" ]]; do
        [[ -n "$path" ]] && sysroots+=("$path")
    done < <(find "$bundle_dir" -maxdepth 6 -type d -path "*musl*.sdk/${SDK%%-*}" 2>/dev/null)
    if [[ ${#sysroots[@]} -ne 1 ]]; then
        listed="none"
        if [[ ${#sysroots[@]} -gt 0 ]]; then
            listed="${sysroots[*]}"
        fi
        fail "expected one ${SDK%%-*} musl sysroot in $bundle_dir, found ${#sysroots[@]}: $listed."
    fi
    sysroot=${sysroots[0]}
    [[ -f "$sysroot/usr/lib/pkgconfig/libxml-2.0.pc" ]] \
        || fail "the Static Linux SDK $WANTED_SDK_ID has no libxml-2.0.pc in $sysroot."
    pc_dir="$SCRATCH/pkgconfig-${SDK%%-*}"
    mkdir -p "$pc_dir"
    sed "s|^prefix=.*|prefix=$sysroot/usr|" "$sysroot/usr/lib/pkgconfig/libxml-2.0.pc" >"$pc_dir/libxml-2.0.pc"
    export PKG_CONFIG_PATH="$pc_dir"
    export PKG_CONFIG_LIBDIR="$pc_dir"
    # Two installed bundles both provide x86_64-swift-linux-musl. Swift 6.4
    # then errors (older SwiftPM picked one of them). A directory that
    # contains only the selected bundle keeps `--swift-sdk <triple>` unique.
    selected_sdks="${SCRATCH}.swift-sdks"
    rm -rf "$selected_sdks"
    mkdir -p "$selected_sdks"
    ln -s "$bundle_dir" "$selected_sdks/$(basename "$bundle_dir")"
fi

# `--product post` builds the CLI and the library it links, not SwiftMail's
# demo executables. Those demos depend on swift-dotenv, which imports Glibc
# unconditionally and does not compile for musl.
build=(swift build -c release --product post --package-path "$ROOT" --scratch-path "$SCRATCH" --swift-sdk "$SDK")
if [[ -n "${selected_sdks:-}" ]]; then
    build+=(--swift-sdks-path "$selected_sdks")
elif [[ -n "${POST_SWIFT_SDKS_PATH:-}" ]]; then
    build+=(--swift-sdks-path "$POST_SWIFT_SDKS_PATH")
fi
[[ -n "${POST_CACHE_PATH:-}" ]] && build+=(--cache-path "$POST_CACHE_PATH")
"${build[@]}"
bin_dir=$("${build[@]}" --show-bin-path)
built="$bin_dir/post"
[[ -x "$built" ]] || fail "the build produced no $built"

# About 70% of the linked file is debug info and the symbol table. Ship `post`
# without them and keep both in post.debug. The link holds that file's name and
# checksum, so a debugger finds it next to `post` and ignores another build's.
stage="$SCRATCH/stage"
rm -rf "$stage"
mkdir -p "$stage"
"$objcopy" --only-keep-debug "$built" "$stage/post.debug"
"$objcopy" --strip-all --add-gnu-debuglink="$stage/post.debug" "$built" "$stage/post"
chmod 755 "$stage/post"
chmod 644 "$stage/post.debug"
ln -s post "$stage/postd"
echo "post: $(($(wc -c <"$built"))) bytes built, $(($(wc -c <"$stage/post"))) bytes stripped, $(($(wc -c <"$stage/post.debug"))) bytes in post.debug"

# The checks from here on look at the stripped binary, the one that ships.
#
# swift:6.4.2-jammy does not ship file(1). The release workflow installs it
# before this script. Without it, still pack the tarball: dying here would
# throw away the static build, and the runner smoke step checks the binary.
if command -v file >/dev/null 2>&1; then
    file_out=$(file "$stage/post")
    echo "$file_out"
    [[ "$file_out" == *"ELF"* && "$file_out" == *"statically linked"* && "$file_out" == *"$file_arch"* ]] \
        || fail "expected a static $file_arch ELF, got: $file_out"
    [[ "$file_out" == *", stripped"* ]] || fail "expected a stripped binary, got: $file_out"
    debug_out=$(file "$stage/post.debug")
    echo "$debug_out"
    [[ "$debug_out" == *"with debug_info, not stripped"* ]] \
        || fail "expected debug info and a symbol table, got: $debug_out"
else
    echo "file(1) is not installed, so this script is not checking that $stage/post is a static $file_arch ELF. The release workflow installs file and checks the binary on the runner."
fi
if command -v ldd >/dev/null 2>&1; then
    ldd_out=$(ldd "$stage/post" 2>&1 || true)
    [[ "$ldd_out" == *"not a dynamic executable"* ]] \
        || fail "expected a fully static binary, ldd says: $ldd_out"
fi

# The binary runs here when the host architecture matches (each release job
# builds its own architecture). A cross-built binary cannot be executed.
if "$stage/post" --version >/dev/null 2>&1; then
    reported=$("$stage/post" --version)
    [[ "$reported" == "$VERSION" ]] || fail "the binary reports version '$reported', expected '$VERSION'"
else
    echo "Not executing $stage/post here; the release workflow runs it in a container of this architecture."
fi

rm -f "$TARBALL" "$DEBUG_TARBALL"
tar -C "$stage" -czf "$TARBALL" post postd
tar -C "$stage" -czf "$DEBUG_TARBALL" post.debug
chmod 644 "$TARBALL" "$DEBUG_TARBALL"
listing=$(tar -tvzf "$TARBALL")
echo "$listing"
grep -q 'postd -> post' <<<"$listing" || grep -q 'postd -> ./post' <<<"$listing" \
    || fail "the tarball has no postd symlink to post"
SHA=$(sha256_file "$TARBALL")
DEBUG_SHA=$(sha256_file "$DEBUG_TARBALL")

echo "$TARBALL"
echo "sha256: $SHA"
echo "$DEBUG_TARBALL"
echo "sha256: $DEBUG_SHA"

if [[ "$STAGE" == build ]]; then
    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        {
            echo "tarball=$TARBALL"
            echo "debug_tarball=$DEBUG_TARBALL"
            echo "sha256=$SHA"
        } >>"$GITHUB_OUTPUT"
    fi
    echo "Built $TARBALL_NAME and $DEBUG_TARBALL_NAME; not uploading them (POST_STAGE=build)"
    exit 0
fi

upload_tarballs
