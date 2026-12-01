#!/usr/bin/env bash
# Gap filling: export-address-map -> candidate-test -> incremental in a one-shot
# Docker container.
#
# Requires an uncovered-lines CSV from gap finding (baseline or PR). The address
# map is built inside the container unless --address-line-map-csv is passed.
# By default the host corpus is bind-mounted read-only at /mounted-candidate-tests
# (no copy); optional -n limits work inside candidate-test. Pass
# --stage-candidate-tests to copy inputs to a temp dir before mounting (first N
# when -n is set, otherwise the full corpus).
#
# Pass --bind-repo to run the local fuzz-fill checkout instead of the copy baked
# into the image at build time.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

if [[ "${IN_CONTAINER:-}" == 1 ]]; then
    # shellcheck source=scripts/lib/docker-coverage-env.sh
    source "${REPO_ROOT}/scripts/lib/docker-coverage-env.sh"
    # shellcheck source=scripts/lib/gap-filling.sh
    source "${REPO_ROOT}/scripts/lib/gap-filling.sh"

    : "${UNCOVERED_CSV:?UNCOVERED_CSV is required}"

    docker_export_coverage_env

    address_map_csv="${LLC_MAP_CSV:-/mounted-output/llc_address_line_map.csv}"
    if [[ -z "${LLC_MAP_CSV:-}" ]]; then
        run_export_address_map "$address_map_csv"
    fi

    run_candidate_test /mounted-output/candidate_tests /mounted-candidate-tests "${CANDIDATE_N:-}"

    run_incremental \
        /mounted-output/incremental \
        "$UNCOVERED_CSV" \
        "$address_map_csv" \
        /mounted-output/candidate_tests
    exit 0
fi

# shellcheck source=scripts/docker/ensure-image.sh
source "${SCRIPT_DIR}/ensure-image.sh"
# shellcheck source=scripts/docker/docker-image-cli.sh
source "${SCRIPT_DIR}/docker-image-cli.sh"
# shellcheck source=scripts/docker/docker-run.sh
source "${SCRIPT_DIR}/docker-run.sh"
# shellcheck source=scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
# shellcheck source=scripts/lib/gap-artifacts.sh
source "${REPO_ROOT}/scripts/lib/gap-artifacts.sh"
# shellcheck source=scripts/lib/candidate-inputs.sh
source "${REPO_ROOT}/scripts/lib/candidate-inputs.sh"

CONTAINER_WORKDIR="${DOCKER_GAP_CONTAINER_WORKDIR}"
CONTAINER_SCRIPT="$(docker_gap_container_script "$0")"

docker_image_cli_init_vars
output_dir=""
llc_address_line_map_csv=""
line_coverage_uncovered_csv=""
jobs=""
bind_repo=0
stage_candidate_tests=0
candidate_tests_dir=""
candidate_n=""

usage() {
    cat <<EOF
Usage: $(basename "$0") --output-dir <path> [options]

Run candidate-test and incremental in a temporary container.
Artifacts are written under --output-dir (mounted at /mounted-output/).

Required:
  --output-dir <path>           Host output directory (created if missing)
  --line-coverage-uncovered-csv <path>
                                Uncovered-lines CSV (``file``, ``line`` columns)
  --candidate-tests-dir <path>  Host corpus root (bind-mounted read-only by default)

Image (one of):
  --image <ref>                 Docker image ref (default: \${IMAGE_NAME:-fuzz-fill-test}:\${IMAGE_TAG:-latest})
  --pr-id <n>                   Use \${IMAGE_NAME:-fuzz-fill-test}:llvm-pr-<n>

Image build (optional; reuses existing image when omitted):
  --build-image                 Build PR image via build-image-pr.sh when missing
  --force-build                 Rebuild PR image even when the tag already exists
  --keep-image                  Keep PR image after run (default: remove when --build-image)
  --llvm-repo <path>            Local llvm-project clone (required with --build-image)
  --auto                        Derive backends and enable_projects from the PR
  --backends <list>             LLVM_TARGETS_TO_BUILD for --build-image
  --allowlist <path|preset>     Allowlist for --build-image
  --github-repo <owner/repo>    GitHub repo hosting the PR (default: llvm/llvm-project)
  --image-name <name>           Image name when using --pr-id (default: fuzz-fill-test)

Options:
  --address-line-map-csv <path> Reuse an existing address map (skip export-address-map)
  --bind-repo                   Mount the local fuzz-fill checkout at ${CONTAINER_WORKDIR}
  --stage-candidate-tests       Copy candidate inputs to a temp dir before mounting
                                (default: bind-mount the full --candidate-tests-dir)
  -n <N>, --n <N>               Run only the first N candidate tests (.ll/.bc, sorted;
                                default: all files under --candidate-tests-dir)
  -j <n>, --jobs <n>            Parallel jobs for candidate-test and ninja (build)
  --help, -h                    Show this help

Examples:
  $(basename "$0") --output-dir ./data \\
      --line-coverage-uncovered-csv line_coverage_uncovered.csv \\
      --candidate-tests-dir /path/to/corpus -j "\$(nproc)"

  $(basename "$0") --output-dir ./data \\
      --line-coverage-uncovered-csv line_coverage_uncovered.csv \\
      --candidate-tests-dir /path/to/corpus -n 100 -j "\$(nproc)"

  $(basename "$0") --pr-id 203468 --output-dir ./data \\
      --line-coverage-uncovered-csv line_coverage_uncovered.csv \\
      --candidate-tests-dir /path/to/corpus -n 100 -j "\$(nproc)"
EOF
}

validate_candidate_n() {
    if [[ -n "$candidate_n" ]] && { [[ ! "$candidate_n" =~ ^[0-9]+$ ]] || [[ "$candidate_n" -eq 0 ]]; }; then
        echo "error: -n/--n must be a positive integer: ${candidate_n}" >&2
        exit 1
    fi
}

while [[ $# -gt 0 ]]; do
    if docker_image_cli_try_parse "$1" "${2:-}"; then
        shift "${DOCKER_IMAGE_CLI_SHIFT}"
        continue
    fi
    if docker_gap_cli_try_parse_common "$1" "${2:-}"; then
        shift "${DOCKER_GAP_CLI_SHIFT}"
        continue
    fi
    case "$1" in
        --output-dir)
            [[ $# -ge 2 ]] || { echo "error: --output-dir requires a value" >&2; exit 2; }
            output_dir="$2"
            shift 2
            ;;
        --line-coverage-uncovered-csv)
            [[ $# -ge 2 ]] || { echo "error: --line-coverage-uncovered-csv requires a value" >&2; exit 2; }
            line_coverage_uncovered_csv="$2"
            shift 2
            ;;
        --address-line-map-csv)
            [[ $# -ge 2 ]] || { echo "error: --address-line-map-csv requires a value" >&2; exit 2; }
            llc_address_line_map_csv="$2"
            shift 2
            ;;
        --stage-candidate-tests)
            stage_candidate_tests=1
            shift
            ;;
        --candidate-tests-dir)
            [[ $# -ge 2 ]] || { echo "error: --candidate-tests-dir requires a value" >&2; exit 2; }
            candidate_tests_dir="$2"
            shift 2
            ;;
        -n|--n)
            [[ $# -ge 2 ]] || { echo "error: $1 requires a value" >&2; exit 2; }
            candidate_n="$2"
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            echo "error: unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
        *)
            echo "error: unexpected argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [[ $# -gt 0 ]]; then
    echo "error: unexpected argument: $1" >&2
    usage >&2
    exit 2
fi

if [[ -z "$output_dir" ]]; then
    echo "error: --output-dir is required" >&2
    usage >&2
    exit 1
fi

if [[ -z "$candidate_tests_dir" ]]; then
    echo "error: --candidate-tests-dir is required" >&2
    usage >&2
    exit 1
fi

validate_candidate_n
if [[ ! -d "$candidate_tests_dir" ]]; then
    echo "error: --candidate-tests-dir is not a directory: ${candidate_tests_dir}" >&2
    exit 1
fi

resolve_gap_profile_csv_paths line_coverage_uncovered_csv llc_address_line_map_csv
validate_jobs "$jobs"

DOCKER_IMAGE_MISSING_HINT="build with ${SCRIPT_DIR}/build-image.sh, or pass --build-image with --llvm-repo and --auto (or --backends/--allowlist)"
docker_image_cli_prepare

container_uncovered_csv="/mounted-profile/line_coverage_uncovered.csv"
container_llc_map_csv="/mounted-profile/llc_address_line_map.csv"

echo "Using coverage profile:"
echo "  uncovered lines: ${line_coverage_uncovered_csv}"
if [[ -n "$llc_address_line_map_csv" ]]; then
    echo "  address map:     ${llc_address_line_map_csv} (reuse)"
else
    echo "  address map:     export-address-map inside container"
fi

mkdir -p "$output_dir"
output_dir="$(realpath "$output_dir")"
candidate_tests_dir="$(realpath "$candidate_tests_dir")"

if [[ "${stage_candidate_tests}" -eq 1 ]]; then
    candidate_staging_dir="$(mktemp -d -t fuzz-fill-candidate-tests.XXXXXX)"
    cleanup_staging() {
        rm -rf "${candidate_staging_dir}"
    }
    trap cleanup_staging EXIT
    stage_candidate_tests "$candidate_tests_dir" "$candidate_n" "$candidate_staging_dir"
    candidate_mount=(-v "${candidate_staging_dir}:/mounted-candidate-tests:ro")
else
    mapfile -t candidate_files < <(collect_candidate_inputs "$candidate_tests_dir")
    if [[ "${#candidate_files[@]}" -eq 0 ]]; then
        echo "error: no .ll or .bc files under --candidate-tests-dir: ${candidate_tests_dir}" >&2
        exit 1
    fi
    candidate_mount=(-v "${candidate_tests_dir}:/mounted-candidate-tests:ro")
    echo "Bind-mounting candidate corpus (no copy): ${candidate_tests_dir}"
fi

rm -rf "${output_dir}/candidate_tests" "${output_dir}/incremental"

docker_env=(
    -e "IN_CONTAINER=1"
    -e "CANDIDATE_N=${candidate_n}"
    -e "UNCOVERED_CSV=${container_uncovered_csv}"
)
if [[ -n "$llc_address_line_map_csv" ]]; then
    docker_env+=(-e "LLC_MAP_CSV=${container_llc_map_csv}")
fi
docker_gap_append_jobs_env docker_env

extra_mounts=(
    -v "${line_coverage_uncovered_csv}:${container_uncovered_csv}:ro"
)
if [[ -n "$llc_address_line_map_csv" ]]; then
    extra_mounts+=(-v "${llc_address_line_map_csv}:${container_llc_map_csv}:ro")
fi
extra_mounts+=("${candidate_mount[@]}")
docker_gap_append_bind_repo_mount extra_mounts

docker_gap_run "$CONTAINER_SCRIPT" "$output_dir" "$image_ref" docker_env extra_mounts

echo "Image: ${image_ref}"
report="${output_dir}/incremental/new_coverage.csv"
echo "Wrote ${report}"
