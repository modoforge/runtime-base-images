# syntax=docker/dockerfile:1

ARG UPSTREAM_IMAGE=scratch
FROM ${UPSTREAM_IMAGE}

ARG UPSTREAM_IMAGE
ARG PYTHON_VERSION
ARG NUMPY_VERSION
ARG TORCH_VERSION
ARG TORCHAUDIO_VERSION=none
ARG TORCHVISION_VERSION=none
ARG TORCHCODEC_VERSION=none
ARG TRITON_VERSION=none
ARG CUDA_VERSION
ARG CUDA_TAG
ARG VLLM_VERSION
ARG IMAGE_PYTHON=python3
ARG PYTHON_PREFIX=

LABEL org.opencontainers.image.title="ModoForge runtime base" \
      io.modoforge.python.version="${PYTHON_VERSION}" \
      io.modoforge.numpy.version="${NUMPY_VERSION}" \
      io.modoforge.torch.version="${TORCH_VERSION}" \
      io.modoforge.triton.version="${TRITON_VERSION}" \
      io.modoforge.cuda.version="${CUDA_VERSION}" \
      io.modoforge.cuda.tag="${CUDA_TAG}" \
      io.modoforge.vllm.version="${VLLM_VERSION}" \
      io.modoforge.upstream.image="${UPSTREAM_IMAGE}"

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_ROOT_USER_ACTION=ignore \
    MODOFORGE_BASE_PYTHON_VERSION=${PYTHON_VERSION} \
    MODOFORGE_BASE_NUMPY_VERSION=${NUMPY_VERSION} \
    MODOFORGE_BASE_TORCH_VERSION=${TORCH_VERSION} \
    MODOFORGE_BASE_TORCHAUDIO_VERSION=${TORCHAUDIO_VERSION} \
    MODOFORGE_BASE_TORCHVISION_VERSION=${TORCHVISION_VERSION} \
    MODOFORGE_BASE_TORCHCODEC_VERSION=${TORCHCODEC_VERSION} \
    MODOFORGE_BASE_TRITON_VERSION=${TRITON_VERSION} \
    MODOFORGE_BASE_CUDA_VERSION=${CUDA_VERSION} \
    MODOFORGE_BASE_CUDA_TAG=${CUDA_TAG} \
    MODOFORGE_BASE_VLLM_VERSION=${VLLM_VERSION} \
    MODOFORGE_IMAGE_PYTHON=${IMAGE_PYTHON} \
    MODOFORGE_BASE_PYTHON_PREFIX=${PYTHON_PREFIX}

USER root
ENTRYPOINT []
CMD ["bash"]

# Upstream vLLM images (for example vllm/vllm-openai:v0.30.0) may use
# `uv pip install --override` (via UV_OVERRIDE=/etc/uv-overrides.txt) to
# upgrade a transitive CUDA library such as nvidia-nccl-cu13 without updating
# the parent wheel's Requires-Dist metadata (torch still pins 2.29.7 while
# 2.30.7 is installed). Downstream ModoForge runtimes install with standard
# `pip install --constraint` and freeze base packages, which cannot override
# Requires-Dist and would otherwise fail with ResolutionImpossible.
#
# Reconcile conflicting installed .dist-info/METADATA and RECORD entries with
# UV_OVERRIDE here at the base-image boundary, re-check consistency from a
# fresh interpreter, and then run read-only base verification.
RUN --network=none \
    --mount=type=tmpfs,target=/tmp \
    --mount=type=bind,source=scripts/sync-uv-overrides.py,target=/run/sync-uv-overrides.py,ro \
    --mount=type=bind,source=scripts/verify-vllm.py,target=/run/verify-vllm.py,ro \
    HOME=/tmp "${MODOFORGE_IMAGE_PYTHON}" -B -E /run/sync-uv-overrides.py \
    && HOME=/tmp "${MODOFORGE_IMAGE_PYTHON}" -B -E /run/sync-uv-overrides.py --check \
    && HOME=/tmp "${MODOFORGE_IMAGE_PYTHON}" -B -E /run/verify-vllm.py
