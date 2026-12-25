#!/usr/bin/env bash
# File (or dry-run) a fuzz-fill tracking issue / comment from a staged PR
# gap-finding results artifact. One open issue per PR; later runs comment.
# Always posts, including zero uncovered lines. Links Actions artifacts.
#
# Usage:
#   pr-gap-file-issue.sh [--dry-run] --actor LOGIN --repo OWNER/NAME \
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
CONTAINER_BUILD_PREFIX="/work/pr-llvm/"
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

pr_id="$(gap_issue_readme_get "$README" pr_id)"
github_repo="$(gap_issue_readme_get "$README" github_repo)"
pr_head="$(gap_issue_readme_get "$README" pr_head)"
generate_html="$(gap_issue_readme_get "$README" generate_html)"
gap_scope_action="$(gap_issue_readme_get "$README" gap_scope_action)"

if [[ -z "$pr_id" || -z "$github_repo" || -z "$pr_head" ]]; then
    echo "error: README-finding.txt missing pr_id, github_repo, or pr_head" >&2
    exit 1
fi

# Label and key lines come from pr_gap_github.py, which also matches them.
mapfile -t issue_keys < <(
    python3 "$ISSUES_PY" keys --llvm-repo "$github_repo" --pr "$pr_id" \
        --run-id "$RUN_ID" --head "$pr_head"
)
if [[ "${#issue_keys[@]}" -ne 5 ]]; then
    echo "error: ${ISSUES_PY} keys failed" >&2
    exit 1
fi
LABEL="${issue_keys[0]}"
tracking_key="${issue_keys[1]}"
workflow_run_key="${issue_keys[2]}"
analyzed_head_line="${issue_keys[3]}"
analyzed_head_key="${issue_keys[4]}"
issue_title="PR Analysis: ${github_repo} pull ${pr_id}"

entries=()
gap_issue_load_uncovered_entries "$CSV" entries "$CONTAINER_BUILD_PREFIX"
count="${#entries[@]}"

ensure_label() {
    gap_issue_gh_retry gh label create "$LABEL" --repo "$REPO" \
        --description "Automated PR gap analysis report from pr-gap-analysis.yml" \
        --color "0E8A16" || true
}

find_open_issue() {
    python3 "$ISSUES_PY" find-open --repo "$REPO" \
        --llvm-repo "$github_repo" --pr "$pr_id"
}

# Prints the issue number when this run already posted there, else nothing.
posted_for_run() {
    python3 "$ISSUES_PY" mentions --repo "$REPO" \
        --issue "$1" --text "$workflow_run_key"
}

fetch_pr_title() {
    local title
    if title="$(gh api "repos/${github_repo}/pulls/${pr_id}" --jq '.title // empty' 2>/dev/null)"; then
        # Inline code: neutralize backticks so the fence stays intact.
        printf '%s' "$title" | tr '`' ' '
    fi
}

build_body() {
    local body pr_title results_name html_name results_id html_id results_url html_url=""

    pr_title="$(fetch_pr_title || true)"
    results_name="gap-finding-results-pr${pr_id}-${RUN_ID}"
    html_name="html-coverage-pr${pr_id}-${RUN_ID}"

    body=""
    # Scheduled / bot-dispatched runs use github-actions[bot]; leave the
    # leading @mention off so the issue does not tag the Actions bot.
    if [[ "$ACTOR" != "github-actions[bot]" ]]; then
        body="@${ACTOR}"$'\n\n'
    fi
    body+="[Pull request](https://redirect.github.com/${github_repo}/pull/${pr_id})"$'\n'
    if [[ -n "$pr_title" ]]; then
        body+="\`${pr_title}\`"$'\n'
    fi
    body+=$'\n'
    body+="${analyzed_head_line}"$'\n'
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
    gap_issue_append_uncovered_list body entries "$github_repo" "$pr_head"
    gap_issue_append_disclaimer body

    body+="${tracking_key}"$'\n'
    body+="${workflow_run_key}"$'\n'
    body+="${analyzed_head_key}"$'\n'
    printf '%s' "$body"
}

body="$(build_body)"

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "=== dry-run ==="
    echo "repo: ${REPO}"
    echo "actor: ${ACTOR}"
    echo "title: ${issue_title}"
    echo "label: ${LABEL}"
    echo "${tracking_key}"
    echo "${workflow_run_key}"
    echo "=== body ==="
    printf '%s\n' "$body"
    exit 0
fi

ensure_label

existing="$(find_open_issue)"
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
