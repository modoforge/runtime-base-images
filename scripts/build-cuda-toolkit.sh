#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${ROOT}/scripts/common.sh"
MATRIX="${ROOT}/cuda-toolkit-matrix.json"
IMAGE_BASE="${IMAGE_BASE:-cuda-toolkit}"
REQUESTED_TAG="all"
DATE_TAG="${DATE_TAG:-}"
DRY_RUN="${DRY_RUN:-0}"

usage() {
  cat <<'EOF'
Usage: scripts/build-cuda-toolkit.sh [options]

Copies upstream CUDA toolkit manifests directly to the configured registry.
This operation always publishes registry tags and never creates local layers.

Options:
  --tag TAG          Copy one matrix tag (default: all).
  --image-base NAME  Destination image repository (default: cuda-toolkit).
  --date-tag DATE    Also publish TAG-YYYYMMDD.
  -h, --help         Show this help.
EOF
}

while (($#)); do
  case "$1" in
    --tag) REQUESTED_TAG="${2:?--tag requires a value}"; shift 2 ;;
    --image-base) IMAGE_BASE="${2:?--image-base requires a value}"; shift 2 ;;
    --date-tag) DATE_TAG="${2:?--date-tag requires a value}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 64 ;;
  esac
done

require_build_tools
validate_matrix_tag "$MATRIX" "$REQUESTED_TAG" "CUDA toolkit"

jq -c --arg requested "$REQUESTED_TAG" \
  '.include[] | select($requested == "all" or .tag == $requested)' "$MATRIX" |
while IFS= read -r row; do
  tag="$(jq -r '.tag' <<<"$row")"
  source="$(jq -r '.source' <<<"$row")"
  tag_args=(--tag "${IMAGE_BASE}:${tag}")
  if [[ -n "$DATE_TAG" ]]; then
    tag_args+=(--tag "${IMAGE_BASE}:${tag}-${DATE_TAG}")
  fi
  run docker buildx imagetools create "${tag_args[@]}" "$source"
done
