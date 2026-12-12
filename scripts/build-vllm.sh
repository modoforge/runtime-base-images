#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MATRIX="${ROOT}/vllm-matrix.json"
IMAGE_BASE="${IMAGE_BASE:-runtime-base}"
REQUESTED_TAG="all"
PLATFORMS="${PLATFORMS:-}"
PUSH=0
VERIFY=0
DATE_TAG="${DATE_TAG:-}"
DRY_RUN="${DRY_RUN:-0}"

usage() {
  cat <<'EOF'
Usage: scripts/build-vllm.sh [options]

Builds ModoForge-labeled vLLM runtime base images from pinned upstream images
without adding filesystem layers.

Options:
  --tag TAG          Build one matrix tag (default: all).
  --image-base NAME  Image repository (default: runtime-base).
  --platforms LIST   Override matrix platforms.
  --push             Push instead of loading into the local Docker store.
  --verify           Verify declared labels/env against installed packages after --load.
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
    --verify) VERIFY=1; shift ;;
    --date-tag) DATE_TAG="${2:?--date-tag requires a value}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 64 ;;
  esac
done

command -v jq >/dev/null || { echo "jq is required" >&2; exit 69; }
command -v docker >/dev/null || { echo "docker is required" >&2; exit 69; }
docker buildx version >/dev/null

if ((VERIFY && PUSH)); then
  echo "--verify requires a local --load build (cannot combine with --push)" >&2
  exit 64
fi

if [[ "$REQUESTED_TAG" != "all" ]] \
    && ! jq -e --arg tag "$REQUESTED_TAG" '.include[] | select(.tag == $tag)' "$MATRIX" >/dev/null; then
  echo "Unknown vLLM image tag: $REQUESTED_TAG" >&2
  exit 64
fi

run() {
  if [[ "$DRY_RUN" == "1" ]]; then
    printf ' +'; printf ' %q' "$@"; printf '\n'
  else
    "$@"
  fi
}

verify_image() {
  local image="$1"
  local row="$2"
  local python_bin
  python_bin="$(jq -r '.image_python // "python3"' <<<"$row")"
  if [[ "$DRY_RUN" != "1" ]]; then
    local labels_json
    labels_json="$(docker image inspect --format '{{json .Config.Labels}}' "$image")"
    jq -e --argjson row "$row" '
      .["io.modoforge.python.version"] == $row.python
      and .["io.modoforge.numpy.version"] == $row.numpy
      and .["io.modoforge.torch.version"] == $row.torch
      and .["io.modoforge.triton.version"] == ($row.triton // "none")
      and .["io.modoforge.cuda.version"] == $row.cuda_version
      and .["io.modoforge.cuda.tag"] == $row.cuda_tag
      and .["io.modoforge.vllm.version"] == $row.vllm
      and .["io.modoforge.upstream.image"] == $row.upstream_image
    ' <<<"$labels_json" >/dev/null || {
      echo "Label verification failed for ${image}: ${labels_json}" >&2
      exit 1
    }
  fi
  run docker run --rm --network none "$image" "$python_bin" -c '
import importlib.metadata as meta
import os
import sys

def base_version(dist_name: str) -> str:
    try:
        return meta.version(dist_name).split("+", 1)[0]
    except meta.PackageNotFoundError:
        return "none"

py_ver = f"{sys.version_info.major}.{sys.version_info.minor}"
assert py_ver == os.environ["MODOFORGE_BASE_PYTHON_VERSION"], (py_ver, os.environ["MODOFORGE_BASE_PYTHON_VERSION"])

expected_prefix = os.environ.get("MODOFORGE_BASE_PYTHON_PREFIX") or sys.base_prefix
assert sys.prefix == expected_prefix, (sys.prefix, expected_prefix)

for dist, env_key in (
    ("numpy", "MODOFORGE_BASE_NUMPY_VERSION"),
    ("torch", "MODOFORGE_BASE_TORCH_VERSION"),
    ("torchaudio", "MODOFORGE_BASE_TORCHAUDIO_VERSION"),
    ("torchvision", "MODOFORGE_BASE_TORCHVISION_VERSION"),
    ("torchcodec", "MODOFORGE_BASE_TORCHCODEC_VERSION"),
    ("triton", "MODOFORGE_BASE_TRITON_VERSION"),
):
    actual = base_version(dist)
    expected = os.environ[env_key]
    assert actual == expected, f"{dist}: actual={actual} expected={expected}"

actual_vllm = meta.version("vllm")
assert actual_vllm == os.environ["MODOFORGE_BASE_VLLM_VERSION"], (actual_vllm, os.environ["MODOFORGE_BASE_VLLM_VERSION"])

import torch
actual_cuda = "cu" + torch.version.cuda.replace(".", "") if torch.version.cuda else "cpu"
assert actual_cuda == os.environ["MODOFORGE_BASE_CUDA_TAG"], (actual_cuda, os.environ["MODOFORGE_BASE_CUDA_TAG"])
torch_ver = meta.version("torch")
print(f"Verified {sys.executable}: py={py_ver} torch={torch_ver} vllm={actual_vllm} cuda={actual_cuda}")
'
}

jq -c --arg requested "$REQUESTED_TAG" \
  '.include[] | select($requested == "all" or .tag == $requested)' "$MATRIX" |
while IFS= read -r row; do
  tag="$(jq -r '.tag' <<<"$row")"
  row_platforms="$(jq -r --arg tag "$tag" \
    '.platforms as $platforms | ($platforms["base-overrides"][$tag] // $platforms.default) | join(",")' \
    "$MATRIX")"
  if [[ -n "$PLATFORMS" ]]; then
    target_platforms="$PLATFORMS"
  elif ((PUSH)); then
    target_platforms="$row_platforms"
  else
    target_platforms="linux/amd64"
  fi

  output_args=(--load)
  if ((PUSH)); then
    output_args=(--push)
  elif [[ "$target_platforms" == *,* ]]; then
    echo "Cannot --load multiple platforms for ${tag}; use --platforms or --push" >&2
    exit 64
  fi

  tag_args=(--tag "${IMAGE_BASE}:${tag}")
  if [[ -n "$DATE_TAG" ]]; then
    tag_args+=(--tag "${IMAGE_BASE}:${tag}-${DATE_TAG}")
  fi

  run docker buildx build \
    --platform "$target_platforms" \
    --file "${ROOT}/runtime-base-vllm.dockerfile" \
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

  if ((VERIFY)); then
    verify_image "${IMAGE_BASE}:${tag}" "$row"
  fi
done
