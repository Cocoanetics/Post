#!/bin/bash
# Shared by the release steps MissionControl runs after tagging a Post release
# (see Scripts/README.md). Everything goes through the GitHub API, so a step
# needs a signed-in `gh` but no clone, SSH key or local git.

set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

VERSION="${MC_RELEASE_VERSION:-${1:-}}"
VERSION="${VERSION#v}"
if [[ -z "$VERSION" ]]; then
    echo "usage: $0 <version>   (or set MC_RELEASE_VERSION)" >&2
    exit 64
fi
TAG="${MC_RELEASE_TAG:-v$VERSION}"
DRY_RUN="${DRY_RUN:-0}"

# SHA-256 of a file. sha256sum is standard on Linux; shasum is standard on macOS.
sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

# Writes every "SHA-256 of `<asset>`: `<sha>`" line in one release-note edit.
# A read-after-write check cannot keep two concurrent editors honest: each can
# verify its own line and still have the other replace the body afterwards.
# Callers that run in parallel must not use this. The release workflow has one
# notes job, which passes every archive in a single call.
# usage: note_release_shas repo tag asset sha [asset sha...]
note_release_shas() {
    local repo="$1" tag="$2"
    shift 2
    if (( $# == 0 || $# % 2 != 0 )); then
        echo "usage: note_release_shas repo tag asset sha [asset sha...]" >&2
        return 64
    fi
    local -a markers=() lines=()
    local asset sha marker line
    while (( $# )); do
        asset="$1"
        sha="$2"
        shift 2
        marker="SHA-256 of \`$asset\`:"
        line="$marker \`$sha\`"
        markers+=("$marker")
        lines+=("$line")
    done
    if [[ "$DRY_RUN" == 1 ]]; then
        local dry
        for dry in "${lines[@]}"; do
            echo "[dry run] would add $dry to $repo release $tag notes"
        done
        return 0
    fi
    local attempt body notes marker_line checksum_line missing
    for attempt in 1 2 3 4 5; do
        # `.body // ""` so a release with no notes (JSON null) is not written back as the word "null".
        body=$(gh release view "$tag" -R "$repo" --json body --jq '.body // ""')
        missing=0
        for checksum_line in "${lines[@]}"; do
            grep -qxF "$checksum_line" <<<"$body" || missing=1
        done
        if [[ "$missing" -eq 0 ]]; then
            printf 'Release notes already record %s\n' "${lines[@]}"
            return 0
        fi
        notes="$body"
        for marker_line in "${markers[@]}"; do
            notes=$(grep -vF "$marker_line" <<<"$notes" || [[ $? -eq 1 ]])
        done
        {
            if [[ -n "$notes" ]]; then
                printf '%s\n\n' "$notes"
            fi
            printf '%s\n' "${lines[@]}"
        } | gh release edit "$tag" -R "$repo" --notes-file -
        body=$(gh release view "$tag" -R "$repo" --json body --jq '.body // ""')
        missing=0
        for checksum_line in "${lines[@]}"; do
            if ! grep -qxF "$checksum_line" <<<"$body"; then
                missing=1
            fi
        done
        if [[ "$missing" -eq 0 ]]; then
            printf 'Noted %s\n' "${lines[@]}"
            return 0
        fi
        sleep "$attempt"
    done
    echo "could not keep the checksums in the $tag release notes" >&2
    return 1
}

# Adds one checksum line. For a single local upload. Parallel jobs must call
# note_release_shas once, with every asset, instead of calling this together.
# usage: note_release_sha repo tag asset sha
note_release_sha() {
    note_release_shas "$1" "$2" "$3" "$4"
}

# Current tip of a branch (commit OID).
branch_head() { # repo branch
    gh api "repos/$1/branches/$2" --jq .commit.sha
}

# The text of a file at a ref (branch name or commit OID).
fetch_file() { # repo ref path
    gh api "repos/$1/contents/$3?ref=$2" --jq .content | base64 -d
}

# One commit on `branch` that replaces each local file at its repo path.
# `expected_head` must be the OID the local files were based on, so a
# concurrent push makes the mutation fail instead of silently overwriting it.
# Prints the new commit OID on success. Returns 2 when expectedHeadOid no
# longer matches (caller should re-fetch and retry).
# usage: commit_files repo branch expected_head "message" path=localfile […]
commit_files() {
    local repo="$1" branch="$2" head="$3" message="$4"
    shift 4
    local additions="[]" pair
    for pair in "$@"; do
        additions=$(jq --arg path "${pair%%=*}" --arg contents "$(base64 -i "${pair#*=}")" \
            '. + [{path: $path, contents: $contents}]' <<<"$additions")
    done
    if [[ "$DRY_RUN" == 1 ]]; then
        echo "[dry run] would commit '$message' to $repo@$branch (head $head): $*"
        return
    fi
    local response oid
    response=$(jq -n --arg repo "$repo" --arg branch "$branch" --arg head "$head" --arg message "$message" \
        --argjson additions "$additions" '{
            query: "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid url } } }",
            variables: { input: {
                branch: { repositoryNameWithOwner: $repo, branchName: $branch },
                expectedHeadOid: $head,
                message: { headline: $message },
                fileChanges: { additions: $additions }
            } }
        }' | gh api graphql --input -)
    if jq -e '.errors' <<<"$response" >/dev/null 2>&1; then
        if jq -e '.errors[] | select(.message | test("expectedHeadOid|Expected the tip"; "i"))' <<<"$response" >/dev/null 2>&1; then
            return 2
        fi
        echo "$response" | jq -r '.errors[].message' >&2
        return 1
    fi
    oid=$(jq -r '.data.createCommitOnBranch.commit.oid' <<<"$response")
    echo "$oid"
}
