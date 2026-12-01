#!/usr/bin/env bash
# Gap-analysis scope helpers (backends, enable_projects, sancov allowlist).
# Source from entrypoints; do not execute directly.

: "${REPO_ROOT:?REPO_ROOT must be set before sourcing gap-scope.sh}"

GAP_SCOPE_DEFAULT_BACKENDS="all"
# Default SanitizerCoverage allowlist when building a Docker image without --auto.
GAP_SCOPE_DEFAULT_SANCOV_ALLOWLIST="${REPO_ROOT}/scripts/allowlist-llvm-clang.txt"

# Map an allowlist file path or preset name to a Docker SANCOV_ALLOWLIST preset.
gap_scope_allowlist_preset() {
    local value="$1"
    local base
    case "$value" in
        amdgpu|spirv|llvm|clang|llvm-clang)
            printf '%s' "$value"
            return 0
            ;;
    esac
    base="$(basename "$value")"
    case "$base" in
        allowlist-amdgpu.txt) printf 'amdgpu' ;;
        allowlist-spirv.txt) printf 'spirv' ;;
        allowlist-llvm.txt) printf 'llvm' ;;
        allowlist-clang.txt) printf 'clang' ;;
        allowlist-llvm-clang.txt) printf 'llvm-clang' ;;
        *)
            echo "error: cannot map allowlist to image preset: ${value}" >&2
            return 1
            ;;
    esac
}

# Resolve a user --allowlist value to an absolute file path.
gap_scope_resolve_allowlist_path() {
    local value="$1"
    case "$value" in
        amdgpu) printf '%s' "${REPO_ROOT}/scripts/allowlist-amdgpu.txt" ;;
        spirv) printf '%s' "${REPO_ROOT}/scripts/allowlist-spirv.txt" ;;
        llvm) printf '%s' "${REPO_ROOT}/scripts/allowlist-llvm.txt" ;;
        clang) printf '%s' "${REPO_ROOT}/scripts/allowlist-clang.txt" ;;
        llvm-clang) printf '%s' "${REPO_ROOT}/scripts/allowlist-llvm-clang.txt" ;;
        *)
            if [[ -f "$value" ]]; then
                realpath "$value"
            else
                echo "error: allowlist file not found: ${value}" >&2
                return 1
            fi
            ;;
    esac
}

# Clang is built when the allowlist instruments clang/lib (manual --allowlist).
gap_scope_enable_projects_for_allowlist() {
    local preset
    preset="$(gap_scope_allowlist_preset "$1")" || return 1
    case "$preset" in
        clang|llvm-clang) printf 'clang' ;;
        *) printf '' ;;
    esac
}

# Parse gap_scope CLI key=value lines into shell variables.
# Sets: gap_scope_action, gap_scope_rule, gap_scope_backends,
#        gap_scope_enable_projects, gap_scope_allowlist, gap_scope_reason
gap_scope_classify_commit() {
    local llvm_repo="$1"
    local commit="$2"
    local line key value

    gap_scope_action=""
    gap_scope_rule=""
    gap_scope_backends=""
    gap_scope_enable_projects=""
    gap_scope_allowlist=""
    gap_scope_reason=""

    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        key="${line%%=*}"
        value="${line#*=}"
        case "$key" in
            action) gap_scope_action="$value" ;;
            rule) gap_scope_rule="$value" ;;
            backends) gap_scope_backends="$value" ;;
            enable_projects) gap_scope_enable_projects="$value" ;;
            allowlist) gap_scope_allowlist="$value" ;;
            reason) gap_scope_reason="$value" ;;
        esac
    done < <(PYTHONPATH="${REPO_ROOT}/src${PYTHONPATH:+:$PYTHONPATH}" \
        python -m gap_scope --llvm-repo "$llvm_repo" --commit "$commit")
}

# Copy a classification into backends, enable_projects, and allowlist.
gap_scope_apply_classification() {
    backends="$gap_scope_backends"
    enable_projects="$gap_scope_enable_projects"
    allowlist="$gap_scope_allowlist"
}

# Fill omitted build flags for a manual (non --auto) Docker image build.
# Allowlist defaults to llvm+clang; enable_projects follows that preset unless
# the caller already set enable_projects explicitly.
gap_scope_fill_build_scope() {
    if [[ -n "${allowlist:-}" ]]; then
        allowlist="$(gap_scope_resolve_allowlist_path "$allowlist")" || return 1
    else
        allowlist="$GAP_SCOPE_DEFAULT_SANCOV_ALLOWLIST"
    fi
    backends="${backends:-$GAP_SCOPE_DEFAULT_BACKENDS}"
    enable_projects="$(gap_scope_enable_projects_for_allowlist "$allowlist")"
}
