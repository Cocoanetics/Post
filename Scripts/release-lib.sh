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

# Adds "SHA-256 of `<asset>`: `<sha>`" to the release notes, replacing an older
# line for that same asset. The macOS and Linux jobs edit the notes at the same
# time, so this re-reads after writing and retries when a concurrent edit
# dropped the line.
# usage: note_release_sha repo tag asset sha
note_release_sha() {
    local repo="$1" tag="$2" asset="$3" sha="$4"
    # A second name in the same `local` is expanded before the first is set.
    local marker="SHA-256 of \`$asset\`:"
    local line="$marker \`$sha\`"
    if [[ "$DRY_RUN" == 1 ]]; then
        echo "[dry run] would add $line to $repo release $tag notes"
        return 0
    fi
    local attempt body notes pause
    for attempt in 1 2 3 4 5; do
        # `.body // ""` so a release with no notes (JSON null) is not written back as the word "null".
        body=$(gh release view "$tag" -R "$repo" --json body --jq '.body // ""')
        if grep -qxF "$line" <<<"$body"; then
            echo "Release notes already record $line"
            return 0
        fi
        notes=$(grep -vF "$marker" <<<"$body" || [[ $? -eq 1 ]])
        printf '%s\n\n%s\n' "$notes" "$line" | gh release edit "$tag" -R "$repo" --notes-file -
        body=$(gh release view "$tag" -R "$repo" --json body --jq '.body // ""')
        if grep -qxF "$line" <<<"$body"; then
            echo "Noted $line"
            return 0
        fi
        # Spread retries so two writers don't keep replacing each other in step.
        pause=$((attempt + $(cksum <<<"$asset" | awk '{print $1 % 3}')))
        sleep "$pause"
    done
    echo "could not keep the sha256 of $asset in the $tag release notes" >&2
    return 1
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
