#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

TMPDIRS=()
cleanup() {
  local dir
  for dir in "${TMPDIRS[@]+"${TMPDIRS[@]}"}"; do
    rm -rf "${dir}"
  done
}
trap cleanup EXIT

# Verify every pip-cache RUN in runtime-base.dockerfile belongs to a stage that declares ARG TARGETARCH.
awk '
  /^FROM / { in_stage = 1; has_targetarch = 0; next }
  in_stage && /^ARG TARGETARCH([[:space:]]|=|$)/ { has_targetarch = 1 }
  in_stage && /^RUN / {
    block = $0
    while (sub(/\\$/, "", block) && (getline nextline) > 0) {
      block = block " " nextline
    }
    if (index(block, "--mount=type=cache,id=pip-${TARGETARCH},target=/root/.cache/pip,sharing=locked") > 0) {
      found++
      if (!has_targetarch) {
        print "pip cache RUN is missing ARG TARGETARCH in its stage" > "/dev/stderr"
        exit 1
      }
    }
  }
  END {
    if (found == 0) {
      print "no pip cache RUN found in runtime-base.dockerfile" > "/dev/stderr"
      exit 1
    }
  }
' runtime-base.dockerfile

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

# Verify install.sh falls back when China mirror dependency completion fails.
run_install_fallback_case() {
  local fail_stage="$1"
  local expected_index="$2"
  local tmpdir
  tmpdir="$(mktemp -d)"
  TMPDIRS+=("${tmpdir}")

  cat >"${tmpdir}/python" <<'EOF'
#!/usr/bin/env sh
set -eu
if [ "${1:-}" = "-" ]; then
  cat >/dev/null
  exit 0
fi
printf '%s\n' "$*" >> "${MOCK_PIP_LOG}"
case "$*" in
  *"--no-index"*)
    [ "${MOCK_FAIL_STAGE}" = "aliyun" ] && exit 1
    exit 0
    ;;
  *"--index-url https://mirrors.nju.edu.cn/pytorch/whl/"*)
    [ "${MOCK_FAIL_STAGE}" = "deps_and_nju" ] && exit 1
    exit 0
    ;;
  *"--index-url https://download.pytorch.org/whl/"*)
    exit 0
    ;;
  *"torch=="*)
    case "${MOCK_FAIL_STAGE}" in
      deps|deps_and_nju) exit 1 ;;
    esac
    exit 0
    ;;
esac
exit 0
EOF
  chmod +x "${tmpdir}/python"

  local rc=0
  PATH="${tmpdir}:${PATH}" \
  MOCK_PIP_LOG="${tmpdir}/pip.log" \
  MOCK_FAIL_STAGE="${fail_stage}" \
  MODOFORGE_USE_CHINA_MIRRORS=1 \
  TORCH_VERSION=2.8.0 \
  NUMPY_VERSION=2.2.6 \
  TORCHAUDIO_VERSION=2.8.0 \
  TORCHVISION_VERSION=0.23.0 \
  TORCHCODEC_VERSION=0.7.0 \
  TRITON_VERSION=3.4.0 \
  CUDA_TAG=cu128 \
    /bin/sh ./install.sh >/dev/null 2>"${tmpdir}/stderr.log" || rc=$?

  if [[ "$rc" -ne 0 ]]; then
    echo "install.sh failed for fail_stage=${fail_stage} (rc=${rc}):" >&2
    cat "${tmpdir}/stderr.log" >&2
    exit 1
  fi

  if [[ -n "${expected_index}" ]]; then
    grep -Fq -- "--index-url ${expected_index}" "${tmpdir}/pip.log"
    if [[ "${expected_index}" == *"mirrors.nju.edu.cn"* ]]; then
      ! grep -Fq -- "download.pytorch.org" "${tmpdir}/pip.log"
    fi
  else
    grep -Fq -- "--no-index" "${tmpdir}/pip.log"
    ! grep -Fq -- "--index-url " "${tmpdir}/pip.log"
  fi
}

run_install_fallback_case "none" ""
run_install_fallback_case "aliyun" "https://mirrors.nju.edu.cn/pytorch/whl/cu128"
run_install_fallback_case "deps" "https://mirrors.nju.edu.cn/pytorch/whl/cu128"
run_install_fallback_case "deps_and_nju" "https://download.pytorch.org/whl/cu128"

echo "test-pytorch-mirrors: OK"
