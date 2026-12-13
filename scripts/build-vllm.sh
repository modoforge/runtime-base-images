#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${ROOT}/scripts/common.sh"
MATRIX="${ROOT}/vllm-matrix.json"
IMAGE_BASE="${IMAGE_BASE:-runtime-base}"
REQUESTED_TAG="all"
PLATFORMS="${PLATFORMS:-}"
PUSH=0
DATE_TAG="${DATE_TAG:-}"
DRY_RUN="${DRY_RUN:-0}"

usage() {
  cat <<'EOF'
Usage: scripts/build-vllm.sh [options]

Builds ModoForge-labeled vLLM runtime base images from pinned upstream images
and verifies declared metadata against installed packages during the build.

Options:
  --tag TAG          Build one matrix tag (default: all).
  --image-base NAME  Image repository (default: runtime-base).
  --platforms LIST   Override matrix platforms.
  --push             Push instead of loading into the local Docker store.
  --date-tag DATE    Also publish TAG-YYYYMMDD.
  -h, --help         Show this help.
EOF
}

while (($#)); do
  case "$1" in
    --tag) REQUESTED_TAG="${2:?--tag requires a value}"; shift 2 ;;
    --image-base) IMAGE_BASE="${2:?--image-base requires a value}"; shift 2 ;;
    --platforms) PLATFORMS="${2:?--platforms requires a value}"; shift 2 ;;
    --push) PUSH=1; shift ;;
    --date-tag) DATE_TAG="${2:?--date-tag requires a value}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 64 ;;
  esac
done

require_build_tools
validate_matrix_tag "$MATRIX" "$REQUESTED_TAG" "vLLM"

jq -c --arg requested "$REQUESTED_TAG" \
  '.include[] | select($requested == "all" or .tag == $requested)' "$MATRIX" |
while IFS= read -r row; do
  tag="$(jq -r '.tag' <<<"$row")"
  row_platforms="$(jq -r --arg tag "$tag" \
    '.platforms as $platforms | ($platforms["base-overrides"][$tag] // $platforms.default) | join(",")' \
    "$MATRIX")"
  target_platforms="$(resolve_matrix_platforms "$row_platforms" "$PLATFORMS" "$PUSH" "$tag")"

  output_args=(--load)
  if ((PUSH)); then
    output_args=(--push)
  fi

  tag_args=(--tag "${IMAGE_BASE}:${tag}")
  if [[ -n "$DATE_TAG" ]]; then
    tag_args+=(--tag "${IMAGE_BASE}:${tag}-${DATE_TAG}")
  fi

  run docker buildx build \
    --platform "$target_platforms" \
    --file "${ROOT}/runtime-base-vllm.dockerfile" \
    --build-arg "BASE_TAG=${tag}" \
    --build-arg "UPSTREAM_IMAGE=$(jq -r '.upstream_image' <<<"$row")" \
    --build-arg "PYTHON_VERSION=$(jq -r '.python' <<<"$row")" \
    --build-arg "NUMPY_VERSION=$(jq -r '.numpy' <<<"$row")" \
    --build-arg "TORCH_VERSION=$(jq -r '.torch' <<<"$row")" \
    --build-arg "TORCHAUDIO_VERSION=$(jq -r '.torchaudio // "none"' <<<"$row")" \
    --build-arg "TORCHVISION_VERSION=$(jq -r '.torchvision // "none"' <<<"$row")" \
    --build-arg "TORCHCODEC_VERSION=$(jq -r '.torchcodec // "none"' <<<"$row")" \
    --build-arg "TRITON_VERSION=$(jq -r '.triton // "none"' <<<"$row")" \
    --build-arg "CUDA_VERSION=$(jq -r '.cuda_version' <<<"$row")" \
    --build-arg "CUDA_TAG=$(jq -r '.cuda_tag' <<<"$row")" \
    --build-arg "VLLM_VERSION=$(jq -r '.vllm' <<<"$row")" \
    --build-arg "IMAGE_PYTHON=$(jq -r '.image_python // "python3"' <<<"$row")" \
    --build-arg "PYTHON_PREFIX=$(jq -r '.python_prefix // ""' <<<"$row")" \
    "${tag_args[@]}" \
    "${output_args[@]}" \
    "$ROOT"
done
