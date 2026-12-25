#!/usr/bin/env bash
# File (or dry-run) a fuzz-fill commit-analysis-result issue / comment from a
# staged commit gap-finding results artifact. One open issue per full SHA;
# later runs comment. Zero-gap runs only comment when an issue already exists.
#
# Usage:
#   commit-gap-file-issue.sh [--dry-run] --actor LOGIN --repo OWNER/NAME \
#     --artifact-dir DIR [--run-id ID] [--server-url URL]
#
# Env (optional; GITHUB_* set in Actions):
#   GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_SERVER_URL, GH_TOKEN

set -euo pipefail

DRY_RUN=0
ACTOR=""
REPO="${GITHUB_REPOSITORY:-}"
ARTIFACT_DIR="${ARTIFACT_DIR:-}"
RUN_ID="${GITHUB_RUN_ID:-}"
SERVER_URL="${GITHUB_SERVER_URL:-https://github.com}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ISSUES_PY="${SCRIPT_DIR}/pr_gap_github.py"
# shellcheck source=lib/gap-issue.sh
source "${SCRIPT_DIR}/lib/gap-issue.sh"
CONTAINER_BUILD_PREFIX="/work/commit-llvm/"
BODY_SOFT_LIMIT=60000
MAX_ATTEMPTS=3

usage() {
    cat <<EOF
Usage: $(basename "$0") [--dry-run] --actor LOGIN --repo OWNER/NAME \\
  --artifact-dir DIR [--run-id ID] [--server-url URL]
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --actor) ACTOR="$2"; shift 2 ;;
        --repo) REPO="$2"; shift 2 ;;
        --artifact-dir) ARTIFACT_DIR="$2"; shift 2 ;;
        --run-id) RUN_ID="$2"; shift 2 ;;
        --server-url) SERVER_URL="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ -z "$ACTOR" || -z "$REPO" || -z "$ARTIFACT_DIR" ]]; then
    echo "error: --actor, --repo, and --artifact-dir are required" >&2
    usage >&2
    exit 2
fi
if [[ -z "$RUN_ID" && "$DRY_RUN" -eq 0 ]]; then
    echo "error: --run-id or GITHUB_RUN_ID is required (unless --dry-run)" >&2
    exit 2
fi
RUN_ID="${RUN_ID:-0}"

README="${ARTIFACT_DIR}/README-finding.txt"
CSV="${ARTIFACT_DIR}/out/commit_lines_report/target_lines_uncovered_pruned.csv"

if [[ ! -f "$README" ]]; then
    echo "error: missing ${README}" >&2
    exit 1
fi
if [[ ! -f "$CSV" ]]; then
    echo "error: missing ${CSV}" >&2
    exit 1
fi

github_repo="$(gap_issue_readme_get "$README" github_repo)"
commit_sha="$(gap_issue_readme_get "$README" commit_sha)"
subject="$(gap_issue_readme_get "$README" subject)"
is_merge="$(gap_issue_readme_get "$README" is_merge)"
generate_html="$(gap_issue_readme_get "$README" generate_html)"
gap_scope_action="$(gap_issue_readme_get "$README" gap_scope_action)"

if [[ -z "$github_repo" || -z "$commit_sha" ]]; then
    echo "error: README-finding.txt missing github_repo or commit_sha" >&2
    exit 1
fi
if [[ ! "$commit_sha" =~ ^[0-9a-fA-F]{40}$ ]]; then
    echo "error: commit_sha must be a full 40-character SHA" >&2
    exit 1
fi

mapfile -t issue_keys < <(
    python3 "$ISSUES_PY" commit-keys --llvm-repo "$github_repo" \
        --sha "$commit_sha" --run-id "$RUN_ID"
)
if [[ "${#issue_keys[@]}" -ne 5 ]]; then
    echo "error: ${ISSUES_PY} commit-keys failed" >&2
    exit 1
fi
LABEL="${issue_keys[0]}"
tracking_key="${issue_keys[1]}"
workflow_run_key="${issue_keys[2]}"
analyzed_commit_line="${issue_keys[3]}"
analyzed_commit_key="${issue_keys[4]}"
short="${commit_sha:0:12}"
issue_title="Commit Analysis: ${github_repo} ${short}"

entries=()
gap_issue_load_uncovered_entries "$CSV" entries "$CONTAINER_BUILD_PREFIX"
count="${#entries[@]}"

ensure_label() {
    gap_issue_gh_retry gh label create "$LABEL" --repo "$REPO" \
        --description "Automated commit gap analysis report from commit-gap-analysis.yml" \
        --color "1D76DB" || true
}

find_open_issue() {
    python3 "$ISSUES_PY" find-open-commit --repo "$REPO" \
        --llvm-repo "$github_repo" --sha "$commit_sha"
}

posted_for_run() {
    python3 "$ISSUES_PY" mentions --repo "$REPO" \
        --issue "$1" --text "$workflow_run_key"
}

build_body() {
    local body results_name html_name results_id html_id results_url html_url=""

    results_name="gap-finding-results-commit${short}-${RUN_ID}"
    html_name="html-coverage-commit${short}-${RUN_ID}"

    body=""
    if [[ "$ACTOR" != "github-actions[bot]" ]]; then
        body="@${ACTOR}"$'\n\n'
    fi
    body+="[Commit](https://redirect.github.com/${github_repo}/commit/${commit_sha})"$'\n'
    if [[ -n "$subject" ]]; then
        # Subjects are code-formatted; neutralize backticks.
        body+="\`$(printf '%s' "$subject" | tr '`' ' ')\`"$'\n'
    fi
    if [[ "$is_merge" == "true" ]]; then
        body+=$'\n'
        body+="Merge commit (compared against first parent)."$'\n'
    fi
    body+=$'\n'
    body+="${analyzed_commit_line}"$'\n'
    body+=$'\n'

    if [[ "$DRY_RUN" -eq 1 ]]; then
        results_url="${SERVER_URL}/${REPO}/actions/runs/${RUN_ID}/artifacts/<results-id>"
        if [[ "${generate_html}" == "true" && "${gap_scope_action}" == "run" ]]; then
            html_url="${SERVER_URL}/${REPO}/actions/runs/${RUN_ID}/artifacts/<html-id>"
        fi
    else
        results_id="$(gap_issue_resolve_artifact_id "$REPO" "$RUN_ID" "$results_name")"
        if [[ -z "$results_id" ]]; then
            echo "error: results artifact ${results_name} not found for run ${RUN_ID}" >&2
            exit 1
        fi
        results_url="${SERVER_URL}/${REPO}/actions/runs/${RUN_ID}/artifacts/${results_id}"
        html_id="$(gap_issue_resolve_artifact_id "$REPO" "$RUN_ID" "$html_name")"
        if [[ -n "$html_id" ]]; then
            html_url="${SERVER_URL}/${REPO}/actions/runs/${RUN_ID}/artifacts/${html_id}"
        fi
    fi

    gap_issue_append_artifact_section body \
        "$results_url" "$results_name" \
        "${html_url}" "$html_name" \
        "$generate_html" "$gap_scope_action" "$DRY_RUN"
    gap_issue_append_uncovered_list body entries "$github_repo" "$commit_sha"
    gap_issue_append_disclaimer body

    body+="${tracking_key}"$'\n'
    body+="${analyzed_commit_key}"$'\n'
    body+="${workflow_run_key}"$'\n'
    printf '%s' "$body"
}

body="$(build_body)"

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "=== dry-run ==="
    echo "repo: ${REPO}"
    echo "actor: ${ACTOR}"
    echo "title: ${issue_title}"
    echo "label: ${LABEL}"
    echo "uncovered: ${count}"
    echo "${tracking_key}"
    echo "${workflow_run_key}"
    echo "=== body ==="
    printf '%s\n' "$body"
    exit 0
fi

existing="$(find_open_issue)"

# Zero gaps: job summary only unless an issue is already open.
if [[ "$count" -eq 0 && -z "${existing:-}" ]]; then
    echo "no uncovered lines and no open issue for ${commit_sha}; skipping file"
    exit 0
fi

ensure_label

if [[ -n "${existing:-}" ]]; then
    posted="$(posted_for_run "$existing")"
    if [[ -n "$posted" ]]; then
        echo "already posted for ${workflow_run_key} on issue #${existing}; skipping"
        echo "${SERVER_URL}/${REPO}/issues/${existing}"
        exit 0
    fi
    gap_issue_gh_retry gh issue comment "$existing" --repo "$REPO" --body "$body" >/dev/null
    echo "commented on ${SERVER_URL}/${REPO}/issues/${existing}"
    echo "${SERVER_URL}/${REPO}/issues/${existing}"
    exit 0
fi

url="$(
    gap_issue_gh_retry gh issue create --repo "$REPO" --title "$issue_title" \
        --label "$LABEL" --body "$body"
)"
echo "filed ${url}"
printf '%s\n' "$url"
