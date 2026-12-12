#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Inspect both output modes without building or publishing any image.
export DRY_RUN=1
unset MODOFORGE_USE_CHINA_MIRRORS
tag="$(jq -r '.include[0].tag' pytorch-matrix.json)"
for target in pytorch push-pytorch; do
  default="$(make "$target" TAG="$tag")"
  enabled="$(MODOFORGE_USE_CHINA_MIRRORS=1 make "$target" TAG="$tag")"
  grep -Fq -- '--build-arg MODOFORGE_USE_CHINA_MIRRORS=0 ' <<<"$default"
  grep -Fq -- '--build-arg MODOFORGE_USE_CHINA_MIRRORS=1 ' <<<"$enabled"
done
