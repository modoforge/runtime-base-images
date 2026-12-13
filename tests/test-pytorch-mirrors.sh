#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Verify runtime-base.dockerfile locks the pip cache per target architecture.
awk '
  /^FROM / { in_stage = 1; has_targetarch = 0; next }
  in_stage && /^ARG TARGETARCH$/ { has_targetarch = 1 }
  in_stage && /^RUN / { in_run = 1; run_has_targetarch = has_targetarch }
  in_run && index($0, "--mount=type=cache,id=pip-${TARGETARCH},target=/root/.cache/pip,sharing=locked") {
    has_pip_cache = run_has_targetarch
  }
  in_run && !/\\$/ { in_run = 0 }
  END { exit !has_pip_cache }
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
  trap 'rm -rf "${tmpdir}"' RETURN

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
    /bin/sh ./install.sh >/dev/null 2>"${tmpdir}/stderr.log"

  if [ -n "${expected_index}" ]; then
    grep -Fq -- "--index-url ${expected_index}" "${tmpdir}/pip.log"
  else
    ! grep -Fq -- "--index-url " "${tmpdir}/pip.log"
  fi
}

run_install_fallback_case "none" ""
run_install_fallback_case "aliyun" "https://mirrors.nju.edu.cn/pytorch/whl/cu128"
run_install_fallback_case "deps" "https://mirrors.nju.edu.cn/pytorch/whl/cu128"
run_install_fallback_case "deps_and_nju" "https://download.pytorch.org/whl/cu128"
