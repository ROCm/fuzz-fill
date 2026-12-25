#!/usr/bin/env bash
# Prepare an llvm-project worktree at a specific commit for gap analysis.
#
# Uses the filtered llvm mirror as an object alternate so shared history is
# not re-downloaded. Fetches only the requested SHA from the remote.
# Never writes into the mirror.
#
# Usage:
#   prepare-commit-llvm.sh --dest DIR --reference MIRROR \
#     --github-repo OWNER/NAME --commit-sha FULL_SHA [--parent-sha FULL_SHA]

set -euo pipefail

dest=""
reference_repo=""
github_repo=""
commit_sha=""
parent_sha=""
commit_file=""

usage() {
    cat <<EOF
Usage: $(basename "$0") --dest DIR --reference MIRROR \\
  --github-repo OWNER/NAME --commit-sha FULL_SHA [--parent-sha FULL_SHA] \\
  [--commit-file PATH]

Checkout FULL_SHA into DIR, borrowing objects from the llvm mirror.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dest) dest="$2"; shift 2 ;;
        --reference) reference_repo="$2"; shift 2 ;;
        --github-repo) github_repo="$2"; shift 2 ;;
        --commit-sha) commit_sha="$2"; shift 2 ;;
        --parent-sha) parent_sha="$2"; shift 2 ;;
        --commit-file) commit_file="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ -z "$dest" || -z "$reference_repo" || -z "$github_repo" || -z "$commit_sha" ]]; then
    echo "error: --dest, --reference, --github-repo and --commit-sha are required" >&2
    usage >&2
    exit 2
fi

if [[ ! "$commit_sha" =~ ^[0-9a-fA-F]{40}$ ]]; then
    echo "error: --commit-sha must be a full 40-character SHA" >&2
    exit 2
fi
if [[ -n "$parent_sha" && ! "$parent_sha" =~ ^[0-9a-fA-F]{40}$ ]]; then
    echo "error: --parent-sha must be a full 40-character SHA" >&2
    exit 2
fi
if [[ ! "$github_repo" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$ ]]; then
    echo "error: invalid github_repo: ${github_repo}" >&2
    exit 2
fi

if [[ ! -d "$reference_repo/.git" && ! -f "$reference_repo/HEAD" ]]; then
    echo "error: reference is not a git repository: ${reference_repo}" >&2
    exit 1
fi

reference_repo="$(realpath "$reference_repo")"
if [[ -d "$reference_repo/.git" ]]; then
    mirror_objects="$(git -C "$reference_repo" rev-parse --git-path objects)"
    # rev-parse --git-path may be relative.
    if [[ "$mirror_objects" != /* ]]; then
        mirror_objects="${reference_repo}/${mirror_objects}"
    fi
else
    # bare repository
    mirror_objects="${reference_repo}/objects"
fi
mirror_objects="$(realpath "$mirror_objects")"

# Snapshot mirror object files so we can assert we did not write into it.
mirror_before="$(mktemp)"
find "$mirror_objects" -type f 2>/dev/null | LC_ALL=C sort >"$mirror_before" || true
trap 'rm -f "$mirror_before"' EXIT

rm -rf "$dest"
mkdir -p "$dest"
git -C "$dest" init
mkdir -p "$dest/.git/objects/info"
printf '%s\n' "$mirror_objects" >"$dest/.git/objects/info/alternates"

export GIT_TERMINAL_PROMPT=0
export GIT_ALLOW_PROTOCOL=https:file

remote_url="https://github.com/${github_repo}.git"
# Local/file remotes are allowed for offline tests (file:// or plain path).
if [[ "${PREPARE_COMMIT_REMOTE_URL:-}" ]]; then
    remote_url="${PREPARE_COMMIT_REMOTE_URL}"
fi

git -C "$dest" remote add origin "$remote_url"
# Fetch the commit (and reachable objects). No --depth: that would make the
# commit look like a root. --filter=blob:none when talking to GitHub; local
# remotes ignore it.
fetch_args=(--no-tags)
if [[ "$remote_url" == https://* ]]; then
    fetch_args+=(--filter=blob:none)
fi
git -C "$dest" fetch "${fetch_args[@]}" origin "$commit_sha"
git -C "$dest" checkout --detach "$commit_sha"

head="$(git -C "$dest" rev-parse HEAD)"
if [[ "$head" != "$commit_sha" ]]; then
    echo "error: checked out ${head}, expected ${commit_sha}" >&2
    exit 1
fi

parent_count="$(git -C "$dest" rev-list --parents -n1 HEAD | awk '{print NF-1}')"
if [[ "$parent_count" -eq 0 ]]; then
    echo "error: root commits are not supported" >&2
    exit 1
fi

actual_parent="$(git -C "$dest" rev-parse HEAD^1)"
if [[ -n "$parent_sha" && "$actual_parent" != "$parent_sha" ]]; then
    echo "error: first parent ${actual_parent} does not match expected ${parent_sha}" >&2
    exit 1
fi

if [[ ! -f "$dest/llvm/CMakeLists.txt" ]]; then
    echo "error: llvm/CMakeLists.txt missing after checkout; not an llvm-project tree?" >&2
    exit 1
fi

# Pull any missing blobs needed to inspect the commit before the build.
git -C "$dest" show --first-parent --name-only --format= HEAD >/dev/null

mirror_after="$(mktemp)"
find "$mirror_objects" -type f 2>/dev/null | LC_ALL=C sort >"$mirror_after" || true
if ! diff -q "$mirror_before" "$mirror_after" >/dev/null; then
    echo "error: prepare-commit-llvm wrote into the mirror at ${reference_repo}" >&2
    diff -u "$mirror_before" "$mirror_after" >&2 || true
    rm -f "$mirror_after"
    exit 1
fi
rm -f "$mirror_after"

if [[ -n "$commit_file" ]]; then
    printf '%s\n' "$head" >"$commit_file"
fi

echo "Prepared ${github_repo}@${head:0:12} (parent ${actual_parent:0:12}) at ${dest}"
