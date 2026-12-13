# ModoForge runtime base images

This repository owns only the reusable OCI base-image sources consumed by
ModoForge runtime images:

- `runtime-base.dockerfile` builds the Python/PyTorch family base.
- `install.sh` installs the selected pinned Python packages.
- `ffmpeg.dockerfile` builds the checksum-pinned FFmpeg foundation.
- `runtime-base-ffmpeg.dockerfile` adds FFmpeg and its runtime libraries to a PyTorch base.
- `runtime-base-vllm.dockerfile` adds ModoForge labels and environment metadata on top of pinned upstream vLLM images and verifies them during the build.
- `pytorch-matrix.json` declares the published PyTorch base variants and platform policy.
- `ffmpeg-pytorch-matrix.json` declares the PyTorch parents that receive the fixed FFmpeg 6.1.6 layer.
- `vllm-matrix.json` declares the pinned upstream vLLM images wrapped with ModoForge metadata.
- `cuda-toolkit-matrix.json` declares the exact upstream CUDA toolkit images published under ModoForge tags.

CUDA toolkit images are copied registry-to-registry with `docker buildx
imagetools create`; they are not rebuilt, unpacked, or given extra layers.

The FFmpeg version and source checksum are fixed in `ffmpeg.dockerfile`; FFmpeg
is not a version matrix.

Published repositories are separated by image responsibility:

- `ghcr.io/modoforge/runtime-base:<torch-tag>` for PyTorch, FFmpeg-PyTorch, and upstream-derived vLLM bases.
- `ghcr.io/modoforge/ffmpeg:6.1.6` for the standalone FFmpeg foundation.
- `ghcr.io/modoforge/cuda-toolkit:<version>-ubuntu22.04` for mirrored CUDA toolkits.

Runtime repositories select the published bases in each runtime's
`pyproject.toml` and check the declarations against these four matrices
with `runtime_config.py check . --base-images-dir ../runtime-base-images`.
Publish new tags before switching consumer repositories to them.
The shared application image templates and installer live in
`modoforge/runtime-common`. The main ModoForge repository maintains the
mappings and templates for its remaining local runtimes.

| Consumer | Base tag | Base requirements |
| --- | --- | --- |
| CosyVoice CPU | `torch2.3.1-py3.10-cpu-ffmpeg6.1.6` | Inherits Triton 2.3.1 for Linux x86-64, as required by the pinned Whisper package. The Linux ARM64 build skips Triton. |
| CosyVoice CUDA | `torch2.3.1-py3.10-cu121-ffmpeg6.1.6` | Supplies CUDA 12.1 and cuDNN 8 through PyTorch 2.3.1. The runtime selects the official CUDA 12 build of ONNX Runtime GPU 1.18.0. |
| MiniMax H3, Flux, MOSS and Qwen image generation | `torch2.13.0-py3.12-cu130` | Provides PyTorch 2.13 with CUDA 13.0. |
| MiniMax H3 video generation | `torch2.13.0-py3.12-cu130-ffmpeg6.1.6` | Adds `ffmpeg`, `ffprobe` and libsndfile to the CUDA 13.0 base. |
| MinerU CUDA | `vllm-openai-v0.30.0` | Wraps pinned upstream `docker.io/vllm/vllm-openai:v0.30.0` with ModoForge labels/ENV, CUDA 13.0 devel toolchain, and precompiled FlashInfer caches. |
| PaddleOCR HPD | `hpd-parsing-vllm-latest-nvidia-gpu` | Wraps pinned upstream `ccr-2vdh3abv-pub.cnc.bj.baidubce.com/paddlepaddle/hpd-parsing-vllm:latest-nvidia-gpu` with ModoForge labels/ENV, CUDA 12.8 devel toolchain, and Paddle's `/home/hpd/venv` custom vLLM environment. |

The vLLM rows in `vllm-matrix.json` wrap digest-pinned upstream OCI images using
`runtime-base-vllm.dockerfile` (`LABEL`, `ENV`, `USER root`, `ENTRYPOINT []`,
and a `RUN --network=none` step that runs `scripts/sync-uv-overrides.py` and
`scripts/verify-vllm.py`). When an upstream image uses `UV_OVERRIDE` (for
example `vllm/vllm-openai:v0.30.0` overriding `nvidia-nccl-cu13` via `uv`),
`sync-uv-overrides.py` reconciles conflicting installed `.dist-info/METADATA`
and `RECORD` entries so downstream ModoForge `pip --constraint` builds remain
self-consistent without altering package code. Every local build and CI publish
automatically verifies both `UV_OVERRIDE` metadata consistency and that the
declared Python, NumPy, PyTorch, Triton, CUDA, and vLLM metadata match the
packages installed in the upstream image before exporting or pushing any tag.

The build context must be this repository root because `runtime-base.dockerfile`
bind-mounts `install.sh`, `runtime-base-ffmpeg.dockerfile` bind-mounts
`scripts/install-ffmpeg-deps.sh`, and `runtime-base-vllm.dockerfile` bind-mounts
`scripts/sync-uv-overrides.py` and `scripts/verify-vllm.py` during the build.

## Local builds and pushes

Five scripts provide one entry point per image family:

- `scripts/build-pytorch.sh`
- `scripts/build-ffmpeg.sh`
- `scripts/build-ffmpeg-pytorch.sh`
- `scripts/build-vllm.sh`
- `scripts/build-cuda-toolkit.sh`

Use the Makefile for common operations:

```shell
make pytorch TAG=torch2.8.0-py3.10-cu128
make ffmpeg
make ffmpeg-pytorch TAG=torch2.8.0-py3.10-cu128-ffmpeg6.1.6
make vllm TAG=vllm-openai-v0.30.0
make push-pytorch TAG=torch2.8.0-py3.10-cu128
make push-vllm TAG=vllm-openai-v0.30.0
make push DATE_TAG="$(TZ=UTC git show -s --format=%cd --date=format-local:%Y%m%d HEAD)"
```

Set `MODOFORGE_USE_CHINA_MIRRORS=1` for `make pytorch`, `make push-pytorch`,
`make ffmpeg-pytorch`, or `make push-ffmpeg-pytorch` to use the China PyPI,
PyTorch, and Debian apt mirrors configured in `install.sh` and
`scripts/install-ffmpeg-deps.sh`. The default is `0`.

Local Docker builds default to `linux/amd64` and load the result into the local
Docker store. Set `PLATFORMS` to select another single local platform. Push
targets preserve matrix platform policy; FFmpeg push defaults to both
`linux/amd64` and `linux/arm64`.

CUDA toolkit images are different: `build-cuda-toolkit.sh` always copies the
upstream registry manifest directly to `PUSH_CUDA_TOOLKIT_IMAGE`. It never
builds or loads a local image, so both `make cuda-toolkit` and
`make push-cuda-toolkit` are publishing operations.

## CI

### Consumer compatibility

`.github/workflows/verify.yml` checks the candidate matrices on pull requests,
pushes to main and manual runs. Each job reads one consumer's main branch
and uses the runtime-common commit pinned by that consumer. The log records
all three commits. The workflow checks declarations only and never builds
or publishes images.

To reproduce a job locally, check out the logged revisions and run the
following from this repository with Python 3.12 and pip or packaging.

```sh
python3 ../runtime-tts/runtime-common/scripts/runtime_config.py check ../runtime-tts --base-images-dir .
```

Substitute the failing consumer for `runtime-tts` in both paths. If the pin
lacks matrix validation, update that consumer's runtime-common submodule.
Add new consumer repositories to the workflow matrix. Publish replacement
tags and migrate consumers before removing old tags or dropping platforms.

### Publishing

Publishing is split into five top-level workflows:

- `.github/workflows/publish-pytorch.yml`
- `.github/workflows/publish-ffmpeg.yml`
- `.github/workflows/publish-ffmpeg-pytorch.yml`
- `.github/workflows/publish-vllm.yml`
- `.github/workflows/publish-cuda-toolkit.yml`

All five publishing workflows are manual-only (`workflow_dispatch`). Commits to
Dockerfiles, scripts, catalogs, or workflows never publish an image. Those
changes remain release candidates until a maintainer explicitly selects a Git
ref in GitHub Actions and starts the corresponding image-family workflow.
Each publish creates the stable version tag and a second tag suffixed with the
selected commit's UTC date in `YYYYMMDD` format. Repeated publishes for the same
version and commit date update those tags normally.

PyTorch, FFmpeg-PyTorch, and CUDA toolkit workflows expand their catalog into
one independently named job per published image tag, with isolated concurrency
keys and `fail-fast: false`. FFmpeg has one fixed-version publish job.

Manual PyTorch, FFmpeg-PyTorch, and CUDA toolkit runs accept one exact image
tag or `all`. The FFmpeg-PyTorch workflow consumes already-published FFmpeg and
PyTorch parent tags; it does not implicitly rebuild either parent family.
