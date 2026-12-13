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

make_tmpdir() {
  local dir
  dir="$(mktemp -d)"
  TMPDIRS+=("${dir}")
  printf '%s' "${dir}"
}

grep -Fq 'source=scripts/install-ffmpeg-deps.sh' runtime-base-ffmpeg.dockerfile

export DRY_RUN=1

expect_exit_64() {
  local rc=0
  "$@" >/dev/null 2>&1 || rc=$?
  if [[ "$rc" -ne 64 ]]; then
    echo "expected exit 64, got ${rc}: $*" >&2
    exit 1
  fi
}

# Resolve representative tags dynamically from matrix files so matrix bumps do not break tests.
cuda_amd64_tag="$(jq -r '
  .platforms as $p
  | .include[]
  | select((($p["base-overrides"][.tag] // $p.default) | index("linux/arm64")) == null)
  | .tag
' pytorch-matrix.json | head -n 1)"
multi_cpu_tag="$(jq -r '
  .platforms as $p
  | .include[]
  | select((($p["base-overrides"][.tag] // $p.default) | length) > 1)
  | .tag
' pytorch-matrix.json | head -n 1)"
ff_cuda_amd64_tag="$(jq -r --arg base "${cuda_amd64_tag}" '.include[] | select(.base_tag == $base) | .tag' ffmpeg-pytorch-matrix.json | head -n 1)"
ff_multi_cpu_tag="$(jq -r --arg base "${multi_cpu_tag}" '.include[] | select(.base_tag == $base) | .tag' ffmpeg-pytorch-matrix.json | head -n 1)"
vllm_amd64_tag="$(jq -r '
  .platforms as $p
  | .include[]
  | select((($p["base-overrides"][.tag] // $p.default) | index("linux/arm64")) == null)
  | .tag
' vllm-matrix.json | head -n 1)"

test -n "${cuda_amd64_tag}"
test -n "${multi_cpu_tag}"
test -n "${ff_cuda_amd64_tag}"
test -n "${ff_multi_cpu_tag}"
test -n "${vllm_amd64_tag}"

# 1. Verify platform validation across matrix build scripts.
expect_exit_64 scripts/build-pytorch.sh --tag "${cuda_amd64_tag}" --platforms linux/arm64
expect_exit_64 scripts/build-ffmpeg-pytorch.sh --tag "${ff_cuda_amd64_tag}" --platforms linux/arm64
expect_exit_64 scripts/build-vllm.sh --tag "${vllm_amd64_tag}" --platforms linux/arm64
expect_exit_64 scripts/build-pytorch.sh --tag "${multi_cpu_tag}" --platforms linux/amd64,linux/arm64

arm_pt="$(scripts/build-pytorch.sh --tag "${multi_cpu_tag}" --platforms linux/arm64)"
grep -Fq -- '--platform linux/arm64 ' <<<"$arm_pt"
arm_ff="$(scripts/build-ffmpeg-pytorch.sh --tag "${ff_multi_cpu_tag}" --platforms linux/arm64)"
grep -Fq -- '--platform linux/arm64 ' <<<"$arm_ff"

default_cuda="$(scripts/build-pytorch.sh --tag "${cuda_amd64_tag}")"
grep -Fq -- '--platform linux/amd64 ' <<<"$default_cuda"
default_multi="$(scripts/build-pytorch.sh --tag "${multi_cpu_tag}")"
grep -Eq -- '--platform linux/(amd64|arm64) ' <<<"$default_multi"

# DRY_RUN=1 must never invoke docker (nor require docker to be installed).
docker_trap_dir="$(make_tmpdir)"
cat > "${docker_trap_dir}/docker" <<'EOF'
#!/usr/bin/env sh
echo "docker must not be called under DRY_RUN=1" >&2
exit 99
EOF
chmod +x "${docker_trap_dir}/docker"
PATH="${docker_trap_dir}:${PATH}" scripts/build-pytorch.sh --tag "${cuda_amd64_tag}" >/dev/null
PATH="${docker_trap_dir}:${PATH}" scripts/build-ffmpeg.sh >/dev/null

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
  tmpdir="$(make_tmpdir)"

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
printf '%s\n' "$*" >> "${APT_LOG}"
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
  exit 42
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
  APT_LOG="${tmpdir}/apt.log" \
  APT_ETC_DIR="${tmpdir}/etc/apt" \
  APT_LISTS_DIR="${tmpdir}/var/lib/apt/lists" \
  LD_SO_CONF_DIR="${tmpdir}/etc/ld.so.conf.d" \
  MODOFORGE_USE_CHINA_MIRRORS="${china_flag}" \
  EXPECT_CHINA="${expect_china}" \
  FAIL_APT="${fail_apt}" \
    /bin/sh scripts/install-ffmpeg-deps.sh >/dev/null 2>"${tmpdir}/stderr.log" || rc=$?

  if [[ "${china_flag}" == "maybe" ]]; then
    [[ "$rc" -eq 64 ]] || { echo "expected exit 64 for invalid flag, got ${rc}" >&2; exit 1; }
    [[ ! -e "${tmpdir}/apt.log" ]] || { echo "apt-get should not run for invalid china flag" >&2; exit 1; }
  elif [[ "${fail_apt}" == "1" ]]; then
    [[ "$rc" -eq 42 ]] || { echo "expected exit 42 when apt fails, got ${rc}" >&2; exit 1; }
    [[ -s "${tmpdir}/apt.log" ]] || { echo "mock apt-get was not invoked" >&2; exit 1; }
  else
    [[ "$rc" -eq 0 ]] || { echo "unexpected failure (rc=${rc}): $(cat "${tmpdir}/stderr.log")" >&2; exit 1; }
    [[ -s "${tmpdir}/apt.log" ]] || { echo "mock apt-get was not invoked" >&2; exit 1; }
    [[ ! -e "${tmpdir}/var/lib/apt/lists/stale-index" ]] || { echo "apt lists not cleaned" >&2; exit 1; }
    [[ "$(cat "${tmpdir}/etc/ld.so.conf.d/ffmpeg.conf")" == "/opt/ffmpeg/lib" ]] || { echo "missing ffmpeg.conf" >&2; exit 1; }
  fi

  [[ "$(cat "${tmpdir}/etc/apt/sources.list.d/debian.sources")" == "${orig_debian}" ]] || { echo "debian.sources not restored" >&2; exit 1; }
  [[ "$(cat "${tmpdir}/etc/apt/sources.list")" == "${orig_list}" ]] || { echo "sources.list not restored" >&2; exit 1; }
  [[ "$(cat "${tmpdir}/etc/apt/apt.conf.d/docker-clean")" == "${orig_clean}" ]] || { echo "docker-clean not restored" >&2; exit 1; }
}

run_ffmpeg_deps_case "0" "0"
run_ffmpeg_deps_case "1" "0"
run_ffmpeg_deps_case "1" "1"
run_ffmpeg_deps_case "maybe" "0"

echo "test-build-scripts-and-ffmpeg-mirrors: OK"
