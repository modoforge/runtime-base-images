#!/usr/bin/env bash
# Shared matrix-build helpers for runtime-base-images build scripts.

if [[ -n "${MODOFORGE_BASE_IMAGES_COMMON_LOADED:-}" ]]; then
  return 0 2>/dev/null || exit 0
fi
readonly MODOFORGE_BASE_IMAGES_COMMON_LOADED=1

run() {
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    printf ' +'; printf ' %q' "$@"; printf '\n'
  else
    "$@"
  fi
}

require_build_tools() {
  command -v jq >/dev/null || { echo "jq is required" >&2; exit 69; }
  if [[ "${DRY_RUN:-0}" != "1" ]]; then
    command -v docker >/dev/null || { echo "docker is required" >&2; exit 69; }
    docker buildx version >/dev/null || { echo "docker buildx is required" >&2; exit 69; }
  fi
}

validate_matrix_tag() {
  local matrix="$1"
  local requested_tag="$2"
  local label="$3"
  if [[ "$requested_tag" != "all" ]] \
      && ! jq -e --arg tag "$requested_tag" '.include[] | select(.tag == $tag)' "$matrix" >/dev/null; then
    echo "Unknown ${label} image tag: ${requested_tag}" >&2
    exit 64
  fi
}

host_linux_platform() {
  case "$(uname -m)" in
    x86_64|amd64) echo "linux/amd64" ;;
    arm64|aarch64) echo "linux/arm64" ;;
    *) echo "linux/amd64" ;;
  esac
}

resolve_matrix_platforms() {
  local row_platforms="$1"
  local requested_platforms="$2"
  local push="$3"
  local tag="$4"
  local target_platforms

  if [[ -n "$requested_platforms" ]]; then
    target_platforms="$requested_platforms"
    local -a requested_list=()
    local -a allowed_list=()
    local p allowed found
    IFS=',' read -r -a requested_list <<< "$target_platforms"
    IFS=',' read -r -a allowed_list <<< "$row_platforms"
    for p in "${requested_list[@]}"; do
      if [[ -z "$p" ]]; then
        echo "Invalid empty platform in --platforms for ${tag}: ${target_platforms}" >&2
        exit 64
      fi
      found=0
      for allowed in "${allowed_list[@]}"; do
        if [[ "$p" == "$allowed" ]]; then
          found=1
          break
        fi
      done
      if [[ "$found" == "0" ]]; then
        echo "Platform '${p}' is not supported for ${tag} (supported: ${row_platforms})" >&2
        exit 64
      fi
    done
  elif ((push)); then
    target_platforms="$row_platforms"
  elif [[ "$row_platforms" != *,* ]]; then
    target_platforms="$row_platforms"
  else
    local host_platform
    host_platform="$(host_linux_platform)"
    if [[ ",${row_platforms}," == *",${host_platform},"* ]]; then
      target_platforms="$host_platform"
    else
      target_platforms="${row_platforms%%,*}"
    fi
  fi

  if ((!push)) && [[ "$target_platforms" == *,* ]]; then
    echo "Cannot --load multiple platforms for ${tag}; use --platforms or --push" >&2
    exit 64
  fi

  printf '%s' "$target_platforms"
}
