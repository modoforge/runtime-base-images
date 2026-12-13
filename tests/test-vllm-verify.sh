#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Verify the vLLM Dockerfile runs optional per-tag hooks and scripts/verify-vllm.py
# inside a single network-disabled RUN instruction.
awk '
  /^RUN / {
    block = $0
    while (sub(/\\$/, "", block) && (getline nextline) > 0) {
      block = block " " nextline
    }
    if (index(block, "source=scripts/verify-vllm.py") > 0) {
      found = 1
      if (index(block, "--network=none") == 0) {
        print "verify-vllm.py RUN is missing --network=none" > "/dev/stderr"
        exit 1
      }
      if (index(block, "source=scripts/vllm-hooks") == 0) {
        print "verify-vllm.py RUN is missing bind mount for scripts/vllm-hooks" > "/dev/stderr"
        exit 1
      }
      if (block !~ /"\$\{MODOFORGE_IMAGE_PYTHON\}"[[:space:]]+(-BE|-EB|-B[[:space:]]+-E|-E[[:space:]]+-B)[[:space:]]+"\/run\/vllm-hooks\/\$\{BASE_TAG\}\.py"/) {
        print "verify-vllm.py RUN does not invoke per-tag vLLM hook with -B and -E" > "/dev/stderr"
        exit 1
      }
      if (block !~ /"\$\{MODOFORGE_IMAGE_PYTHON\}"[[:space:]]+(-BE|-EB|-B[[:space:]]+-E|-E[[:space:]]+-B)[[:space:]]+.*\/run\/verify-vllm\.py/) {
        print "verify-vllm.py RUN does not invoke MODOFORGE_IMAGE_PYTHON with -B and -E" > "/dev/stderr"
        exit 1
      }
    }
  }
  END {
    if (!found) {
      print "verify-vllm.py RUN not found in runtime-base-vllm.dockerfile" > "/dev/stderr"
      exit 1
    }
  }
' runtime-base-vllm.dockerfile

# Inspect dry-run build and push commands for every declared vLLM row.
export DRY_RUN=1
count=0
while IFS= read -r tag; do
  [[ -n "$tag" ]] || continue
  count=$((count + 1))
  local_cmd="$(make vllm TAG="$tag")"
  push_cmd="$(make push-vllm TAG="$tag")"
  grep -Fq -- "--file $(pwd)/runtime-base-vllm.dockerfile" <<<"$local_cmd"
  grep -Fq -- "--build-arg BASE_TAG=$tag" <<<"$local_cmd"
  grep -Fq -- "--load" <<<"$local_cmd"
  grep -Fq -- "--push" <<<"$push_cmd"
done < <(jq -r '.include[].tag' vllm-matrix.json)
[[ "$count" -gt 0 ]] || { echo "vllm-matrix.json has no entries" >&2; exit 1; }

echo "test-vllm-verify: OK"
