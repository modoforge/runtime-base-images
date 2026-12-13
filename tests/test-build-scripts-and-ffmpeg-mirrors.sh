#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

sh -n scripts/install-ffmpeg-deps.sh
bash -n scripts/common.sh scripts/build-ffmpeg.sh scripts/build-pytorch.sh scripts/build-ffmpeg-pytorch.sh scripts/build-vllm.sh scripts/build-cuda-toolkit.sh
grep -Fq 'source=scripts/install-ffmpeg-deps.sh' runtime-base-ffmpeg.dockerfile

export DRY_RUN=1

# 1. Verify platform validation across matrix build scripts.
expect_exit_64() {
  local rc=0
  "$@" >/dev/null 2>&1 || rc=$?
  if [[ "$rc" -ne 64 ]]; then
    echo "expected exit 64, got ${rc}: $*" >&2
    exit 1
  fi
}

# Unsupported arm64 on amd64-only CUDA / FFmpeg-CUDA / vLLM rows must fail with exit 64.
expect_exit_64 scripts/build-pytorch.sh --tag torch2.8.0-py3.10-cu128 --platforms linux/arm64
expect_exit_64 scripts/build-ffmpeg-pytorch.sh --tag torch2.8.0-py3.10-cu128-ffmpeg6.1.6 --platforms linux/arm64
expect_exit_64 scripts/build-vllm.sh --tag vllm-openai-v0.30.0 --platforms linux/arm64

# Multi-platform local --load must fail with exit 64.
expect_exit_64 scripts/build-pytorch.sh --tag torch2.3.1-py3.10-cpu --platforms linux/amd64,linux/arm64

# Valid subset platform on multi-arch CPU rows must succeed.
arm_pt="$(scripts/build-pytorch.sh --tag torch2.3.1-py3.10-cpu --platforms linux/arm64)"
grep -Fq -- '--platform linux/arm64 ' <<<"$arm_pt"
arm_ff="$(scripts/build-ffmpeg-pytorch.sh --tag torch2.3.1-py3.10-cpu-ffmpeg6.1.6 --platforms linux/arm64)"
grep -Fq -- '--platform linux/arm64 ' <<<"$arm_ff"

# Omitting --platforms resolves a valid single platform for local --load.
default_cuda="$(scripts/build-pytorch.sh --tag torch2.8.0-py3.10-cu128)"
grep -Fq -- '--platform linux/amd64 ' <<<"$default_cuda"
default_multi="$(scripts/build-pytorch.sh --tag torch2.3.1-py3.10-cpu)"
grep -Eq -- '--platform linux/(amd64|arm64) ' <<<"$default_multi"

# DRY_RUN=1 must succeed even without docker installed on PATH.
no_docker_dir="$(mktemp -d)"
trap 'rm -rf "${no_docker_dir}"' EXIT
for tool in jq dirname uname; do
  ln -s "$(command -v "$tool")" "${no_docker_dir}/${tool}"
done
PATH="${no_docker_dir}" "$(command -v bash)" scripts/build-pytorch.sh --tag torch2.8.0-py3.10-cu128 >/dev/null
PATH="${no_docker_dir}" "$(command -v bash)" scripts/build-ffmpeg.sh >/dev/null

# 2. Verify MODOFORGE_USE_CHINA_MIRRORS forwarding for FFmpeg-PyTorch builds.
unset MODOFORGE_USE_CHINA_MIRRORS
ff_tag="$(jq -r '.include[0].tag' ffmpeg-pytorch-matrix.json)"
for target in ffmpeg-pytorch push-ffmpeg-pytorch; do
  default_cmd="$(make "$target" TAG="$ff_tag")"
  enabled_cmd="$(MODOFORGE_USE_CHINA_MIRRORS=1 make "$target" TAG="$ff_tag")"
  grep -Fq -- '--build-arg MODOFORGE_USE_CHINA_MIRRORS=0 ' <<<"$default_cmd"
  grep -Fq -- '--build-arg MODOFORGE_USE_CHINA_MIRRORS=1 ' <<<"$enabled_cmd"
done

# 3. Verify scripts/install-ffmpeg-deps.sh mirror rewriting, restoration, and error handling offline.
run_ffmpeg_deps_case() {
  local china_flag="$1"
  local fail_apt="$2"
  local tmpdir
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "${tmpdir}"' RETURN

  mkdir -p "${tmpdir}/bin" "${tmpdir}/etc/apt/sources.list.d" "${tmpdir}/etc/apt/apt.conf.d" \
    "${tmpdir}/etc/ld.so.conf.d" "${tmpdir}/var/lib/apt/lists"

  local orig_debian='URIs: http://deb.debian.org/debian'
  local orig_list='deb http://security.debian.org/debian-security bookworm-security main'
  local orig_clean='DPkg::Post-Invoke { "rm -f /var/cache/apt/archives/*.deb"; };'
  printf '%s\n' "${orig_debian}" > "${tmpdir}/etc/apt/sources.list.d/debian.sources"
  printf '%s\n' "${orig_list}" > "${tmpdir}/etc/apt/sources.list"
  printf '%s\n' "${orig_clean}" > "${tmpdir}/etc/apt/apt.conf.d/docker-clean"
  touch "${tmpdir}/var/lib/apt/lists/stale-index"

  cat > "${tmpdir}/bin/apt-get" <<'EOF'
#!/usr/bin/env sh
set -eu
if [ -e "${APT_ETC_DIR}/apt.conf.d/docker-clean" ]; then
  echo "docker-clean was not removed during apt-get" >&2
  exit 11
fi
if [ "${EXPECT_CHINA}" = "1" ]; then
  grep -Fq 'http://mirrors.tuna.tsinghua.edu.cn/debian' "${APT_ETC_DIR}/sources.list.d/debian.sources" || exit 12
  grep -Fq 'http://mirrors.tuna.tsinghua.edu.cn/debian-security' "${APT_ETC_DIR}/sources.list" || exit 13
else
  grep -Fq 'http://deb.debian.org/debian' "${APT_ETC_DIR}/sources.list.d/debian.sources" || exit 14
  grep -Fq 'http://security.debian.org/debian-security' "${APT_ETC_DIR}/sources.list" || exit 15
fi
if [ "${FAIL_APT}" = "1" ]; then
  exit 1
fi
exit 0
EOF
  cat > "${tmpdir}/bin/ldconfig" <<'EOF'
#!/usr/bin/env sh
exit 0
EOF
  cat > "${tmpdir}/bin/ffmpeg" <<'EOF'
#!/usr/bin/env sh
args="$*"
case "${args}" in
  *"encoder="*)
    name="${args##*encoder=}"
    printf 'Encoder %s\n' "${name}"
    ;;
  *"filter="*)
    name="${args##*filter=}"
    printf 'Filter %s\n' "${name}"
    ;;
  *)
    printf 'ffmpeg version 6.1.6\n'
    ;;
esac
EOF
  cat > "${tmpdir}/bin/ffprobe" <<'EOF'
#!/usr/bin/env sh
printf 'ffprobe version 6.1.6\n'
EOF
  chmod +x "${tmpdir}/bin/apt-get" "${tmpdir}/bin/ldconfig" "${tmpdir}/bin/ffmpeg" "${tmpdir}/bin/ffprobe"

  local expect_china=0
  [[ "${china_flag}" == "1" ]] && expect_china=1

  local rc=0
  PATH="${tmpdir}/bin:${PATH}" \
  APT_ETC_DIR="${tmpdir}/etc/apt" \
  APT_LISTS_DIR="${tmpdir}/var/lib/apt/lists" \
  LD_SO_CONF_DIR="${tmpdir}/etc/ld.so.conf.d" \
  MODOFORGE_USE_CHINA_MIRRORS="${china_flag}" \
  EXPECT_CHINA="${expect_china}" \
  FAIL_APT="${fail_apt}" \
    /bin/sh scripts/install-ffmpeg-deps.sh >/dev/null 2>"${tmpdir}/stderr.log" || rc=$?

  if [[ "${china_flag}" == "maybe" ]]; then
    [[ "$rc" -eq 64 ]] || { echo "expected exit 64 for invalid flag, got ${rc}" >&2; exit 1; }
  elif [[ "${fail_apt}" == "1" ]]; then
    [[ "$rc" -ne 0 ]] || { echo "expected non-zero exit when apt fails" >&2; exit 1; }
  else
    [[ "$rc" -eq 0 ]] || { echo "unexpected failure (rc=${rc}): $(cat "${tmpdir}/stderr.log")" >&2; exit 1; }
    [[ ! -e "${tmpdir}/var/lib/apt/lists/stale-index" ]] || { echo "apt lists not cleaned" >&2; exit 1; }
    [[ "$(cat "${tmpdir}/etc/ld.so.conf.d/ffmpeg.conf")" == "/opt/ffmpeg/lib" ]] || { echo "missing ffmpeg.conf" >&2; exit 1; }
  fi

  # Original apt sources and docker-clean must always be restored cleanly.
  [[ "$(cat "${tmpdir}/etc/apt/sources.list.d/debian.sources")" == "${orig_debian}" ]] || { echo "debian.sources not restored" >&2; exit 1; }
  [[ "$(cat "${tmpdir}/etc/apt/sources.list")" == "${orig_list}" ]] || { echo "sources.list not restored" >&2; exit 1; }
  [[ "$(cat "${tmpdir}/etc/apt/apt.conf.d/docker-clean")" == "${orig_clean}" ]] || { echo "docker-clean not restored" >&2; exit 1; }
}

run_ffmpeg_deps_case "0" "0"
run_ffmpeg_deps_case "1" "0"
run_ffmpeg_deps_case "1" "1"
run_ffmpeg_deps_case "maybe" "0"

echo "test-build-scripts-and-ffmpeg-mirrors: OK"
