#!/usr/bin/env bash
# Validate and resolve a public GitHub commit for commit-gap-analysis.
#
# Prints key=value lines for GitHub Actions step outputs:
#   github_repo, commit_sha, parent_sha, is_merge, on_default_branch, subject
#
# Usage:
#   resolve-commit.sh --github-repo OWNER/NAME --commit-sha SHA
#
# Env:
#   GH_TOKEN / gh authentication for API access (skipped when GH_MOCK_DIR is set)

set -euo pipefail

github_repo=""
commit_sha=""

usage() {
    cat <<EOF
Usage: $(basename "$0") --github-repo OWNER/NAME --commit-sha SHA

Resolve a public GitHub commit. Prints key=value lines:
  github_repo, commit_sha, parent_sha, is_merge, on_default_branch, subject
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --github-repo) github_repo="$2"; shift 2 ;;
        --commit-sha) commit_sha="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ -z "$github_repo" || -z "$commit_sha" ]]; then
    echo "error: --github-repo and --commit-sha are required" >&2
    usage >&2
    exit 2
fi

# owner/name with safe characters; reject . and .. as path segments.
if [[ ! "$github_repo" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$ ]]; then
    echo "error: invalid github_repo: ${github_repo}" >&2
    exit 2
fi
owner="${github_repo%%/*}"
name="${github_repo#*/}"
if [[ "$owner" == "." || "$owner" == ".." || "$name" == "." || "$name" == ".." ]]; then
    echo "error: invalid github_repo path segment: ${github_repo}" >&2
    exit 2
fi

if [[ ! "$commit_sha" =~ ^[0-9a-fA-F]{7,40}$ ]]; then
    echo "error: commit_sha must be 7-40 hex characters: ${commit_sha}" >&2
    exit 2
fi

gh_api() {
    local path="$1"
    if [[ -n "${GH_MOCK_DIR:-}" ]]; then
        local file="${GH_MOCK_DIR}/${path//\//_}.json"
        if [[ ! -f "$file" ]]; then
            echo "error: mock missing for ${path}" >&2
            return 1
        fi
        cat "$file"
        return 0
    fi
    gh api "$path"
}

repo_json="$(gh_api "repos/${github_repo}")" || {
    echo "error: repository not found or not public: ${github_repo}" >&2
    exit 1
}

canonical="$(printf '%s' "$repo_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["full_name"])')"
private="$(printf '%s' "$repo_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("true" if d.get("private") else "false")')"
default_branch="$(printf '%s' "$repo_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("default_branch") or "")')"

if [[ "$private" == "true" ]]; then
    echo "error: repository is private: ${canonical}" >&2
    exit 1
fi

commit_json="$(gh_api "repos/${canonical}/commits/${commit_sha}")" || {
    echo "error: commit not found or not public: ${github_repo}@${commit_sha}" >&2
    exit 1
}

full_sha="$(printf '%s' "$commit_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["sha"])')"
# Prefix check: short SHA must resolve to a commit that starts with the input,
# so a hex-looking branch name cannot silently replace it.
input_lc="$(printf '%s' "$commit_sha" | tr 'A-F' 'a-f')"
full_lc="$(printf '%s' "$full_sha" | tr 'A-F' 'a-f')"
if [[ "${full_lc}" != "${input_lc}"* ]]; then
    echo "error: resolved SHA ${full_sha} does not start with input ${commit_sha}" >&2
    exit 1
fi

parent_count="$(printf '%s' "$commit_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(len(d.get("parents") or []))')"
if [[ "$parent_count" -eq 0 ]]; then
    echo "error: root commits are not supported (would analyse the whole tree)" >&2
    exit 1
fi

parent_sha="$(printf '%s' "$commit_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["parents"][0]["sha"])')"
is_merge="false"
if [[ "$parent_count" -gt 1 ]]; then
    is_merge="true"
fi

subject="$(printf '%s' "$commit_json" | python3 -c '
import json,sys
d=json.load(sys.stdin)
msg=(d.get("commit") or {}).get("message") or ""
print(msg.splitlines()[0] if msg else "")
' | tr '`' ' ' | tr '\n\r' '  ')"

on_default="false"
if [[ -n "$default_branch" ]]; then
    # compare API: status behind/ahead/identical/diverged; "ahead" or
    # "identical" means the commit is an ancestor of (or is) the tip.
    if compare_json="$(gh_api "repos/${canonical}/compare/${full_sha}...${default_branch}" 2>/dev/null)"; then
        status="$(printf '%s' "$compare_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("status") or "")')"
        if [[ "$status" == "ahead" || "$status" == "identical" ]]; then
            on_default="true"
        fi
    fi
fi

printf 'github_repo=%s\n' "$canonical"
printf 'commit_sha=%s\n' "$full_sha"
printf 'parent_sha=%s\n' "$parent_sha"
printf 'is_merge=%s\n' "$is_merge"
printf 'on_default_branch=%s\n' "$on_default"
printf 'subject=%s\n' "$subject"
