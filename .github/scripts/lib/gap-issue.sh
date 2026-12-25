#!/usr/bin/env bash
# Shared helpers for PR and commit gap-analysis issue filing.
# Sourced by pr-gap-file-issue.sh and commit-gap-file-issue.sh.
#
# Expects the caller to have set (or to set before use):
#   MAX_ATTEMPTS, BODY_SOFT_LIMIT
# Optional: CONTAINER_BUILD_PREFIX (default /work/pr-llvm/)

# shellcheck disable=SC2034  # sourced; callers own some variables

GAP_ISSUE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${MAX_ATTEMPTS:=3}"
: "${BODY_SOFT_LIMIT:=60000}"
: "${CONTAINER_BUILD_PREFIX:=/work/pr-llvm/}"

gap_issue_readme_get() {
    local readme="$1" key="$2"
    awk -F': ' -v k="$key" '$1 == k { v=$2; for (i=3;i<=NF;i++) v=v FS $i; found=v }
         END { if (found != "") print found }' "$readme"
}

gap_issue_gh_retry() {
    local attempt=1 delay=2
    local out status
    while true; do
        status=0
        out="$("$@" 2>&1)" || status=$?
        if [[ "$status" -eq 0 ]]; then
            printf '%s' "$out"
            return 0
        fi
        if [[ "$attempt" -ge "$MAX_ATTEMPTS" ]]; then
            echo "$out" >&2
            return "$status"
        fi
        if printf '%s' "$out" | grep -Eqi 'HTTP 5[0-9][0-9]|rate.?limit|timed out|connection|EOF|temporary'; then
            echo "warning: attempt ${attempt}/${MAX_ATTEMPTS} failed; retrying in ${delay}s" >&2
            echo "$out" >&2
            sleep "$delay"
            attempt=$((attempt + 1))
            delay=$((delay * 2))
            continue
        fi
        echo "$out" >&2
        return "$status"
    done
}

# Populate the named array with unique file<TAB>line entries from a pruned CSV.
gap_issue_load_uncovered_entries() {
    local csv="$1"
    local -n _entries_ref="$2"
    local prefix="${3:-$CONTAINER_BUILD_PREFIX}"
    mapfile -t _entries_ref < <(
        awk -F',' -v prefix="$prefix" '
            NR == 1 { next }
            NF < 2 { next }
            {
                file = $1
                line = $2
                if (index(file, prefix) == 1)
                    file = substr(file, length(prefix) + 1)
                key = file SUBSEP line
                if (!(key in seen)) {
                    seen[key] = 1
                    print file "\t" line
                }
            }
        ' "$csv" | LC_ALL=C sort
    )
}

gap_issue_resolve_artifact_id() {
    local repo="$1" run_id="$2" name="$3" ids
    ids="$(
        gap_issue_gh_retry gh api --paginate \
            "repos/${repo}/actions/runs/${run_id}/artifacts" \
            --jq ".artifacts[] | select(.name == \"${name}\" and .expired == false) | .id"
    )"
    printf '%s' "${ids%%$'\n'*}"
}

gap_issue_append_artifact_section() {
    local -n _body_ref="$1"
    local results_url="$2" results_name="$3"
    local html_url="${4:-}" html_name="${5:-}"
    local generate_html="${6:-}" gap_scope_action="${7:-}" dry_run="${8:-0}"

    _body_ref+="Artifacts expire after 7 days:"$'\n'
    _body_ref+=$'\n'
    _body_ref+="- [Results](${results_url}) (\`${results_name}\`)"$'\n'
    if [[ -n "${html_url}" ]]; then
        _body_ref+="- [HTML report](${html_url}) (\`${html_name}\`)"$'\n'
    else
        if [[ "${generate_html}" == "true" && "${gap_scope_action}" == "run" && "$dry_run" -eq 0 ]]; then
            _body_ref+="- HTML report was expected but not found among this run's artifacts."$'\n'
        else
            _body_ref+="- HTML report was not produced for this run."$'\n'
        fi
    fi
    _body_ref+=$'\n'
}

# Append uncovered-line list; may truncate. Uses redirect.github.com blob links.
gap_issue_append_uncovered_list() {
    local -n _body_ref="$1"
    local -n _entries_ref="$2"
    local github_repo="$3" blob_rev="$4"
    local count="${#_entries_ref[@]}"
    local i=0 file line link truncated=0 candidate

    _body_ref+="Uncovered lines: ${count}"$'\n'
    _body_ref+=$'\n'
    if [[ "$count" -eq 0 ]]; then
        _body_ref+="None"$'\n'
        return 0
    fi
    for entry in "${_entries_ref[@]}"; do
        file="${entry%%$'\t'*}"
        line="${entry#*$'\t'}"
        link="https://redirect.github.com/${github_repo}/blob/${blob_rev}/${file}#L${line}"
        i=$((i + 1))
        candidate="${_body_ref}${i}. ${link}"$'\n'
        if [[ ${#candidate} -gt $((BODY_SOFT_LIMIT - 4000)) ]]; then
            truncated=1
            break
        fi
        _body_ref="$candidate"
    done
    if [[ "$truncated" -eq 1 ]]; then
        _body_ref+=$'\n'
        _body_ref+="*(List truncated at ${i} of ${count} lines. Full CSV is in the Results artifact as \`out/commit_lines_report/target_lines_uncovered_pruned.csv\`.)*"$'\n'
    fi
}

gap_issue_append_disclaimer() {
    local -n _body_ref="$1"
    _body_ref+=$'\n'
    _body_ref+="> [!IMPORTANT]"$'\n'
    _body_ref+="> We encourage you to review and assess whether these findings are worth sharing. Keep a human in the loop before posting anything to LLVM, and follow the LLVM contribution guidelines."$'\n'
    _body_ref+=">"$'\n'
    _body_ref+="> fuzz-fill finds coverage gaps in the analyzed change using SanitizerCoverage instrumentation and it may not report every uncovered line. Failures in the LLVM test suite could potentially also leave the coverage analysis incomplete."$'\n'
    _body_ref+=">"$'\n'
    _body_ref+="> Some reported gaps are covered only by a build setting we may leave off, such as an extra runtime. That is uncommon for typical PRs: we usually build all backends (and Clang when necessary) and run the full test suite. Broader build support is possible — tell us if that would help."$'\n'
    _body_ref+=$'\n'
}
