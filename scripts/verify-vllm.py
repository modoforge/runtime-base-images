#!/usr/bin/env python3
"""Verify declared ModoForge base metadata against packages installed in a vLLM image."""

from __future__ import annotations

import importlib.metadata as meta
import os
import sys


ENV_PREFIX_VARS = ("VIRTUAL_ENV", "CONDA_PREFIX", "UV_PROJECT_ENVIRONMENT")
FORBIDDEN_PYTHON_VARS = ("PYTHONHOME", "PYTHONPATH")


def check_python_environment() -> None:
    for var in FORBIDDEN_PYTHON_VARS:
        value = os.environ.get(var)
        if value:
            raise AssertionError(f"{var}: must not be set (actual={value!r})")

    declared_prefix = os.environ.get("MODOFORGE_BASE_PYTHON_PREFIX", "")
    if declared_prefix:
        if not os.path.isabs(declared_prefix):
            raise AssertionError(
                f"MODOFORGE_BASE_PYTHON_PREFIX: must be absolute (actual={declared_prefix!r})"
            )
        expected_prefix = os.path.realpath(declared_prefix)
    else:
        expected_prefix = os.path.realpath(sys.base_prefix)

    actual_prefix = os.path.realpath(sys.prefix)
    if actual_prefix != expected_prefix:
        raise AssertionError(f"sys.prefix: actual={actual_prefix} expected={expected_prefix}")

    for var in ENV_PREFIX_VARS:
        value = os.environ.get(var)
        if not value:
            continue
        if not declared_prefix:
            raise AssertionError(
                f"{var}: must not be set without MODOFORGE_BASE_PYTHON_PREFIX (actual={value!r})"
            )
        if not os.path.isabs(value) or os.path.realpath(value) != expected_prefix:
            raise AssertionError(f"{var}: actual={value!r} expected={expected_prefix}")


def base_version(dist_name: str) -> str:
    try:
        return meta.version(dist_name).split("+", 1)[0]
    except meta.PackageNotFoundError:
        return "none"


def verify() -> str:
    py_ver = f"{sys.version_info.major}.{sys.version_info.minor}"
    expected_py = os.environ["MODOFORGE_BASE_PYTHON_VERSION"]
    if py_ver != expected_py:
        raise AssertionError(f"python: actual={py_ver} expected={expected_py}")

    check_python_environment()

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
        if actual != expected:
            raise AssertionError(f"{dist}: actual={actual} expected={expected}")

    actual_vllm = meta.version("vllm")
    expected_vllm = os.environ["MODOFORGE_BASE_VLLM_VERSION"]
    if actual_vllm != expected_vllm:
        raise AssertionError(f"vllm: actual={actual_vllm} expected={expected_vllm}")

    import numpy
    import torch

    actual_cuda_version = torch.version.cuda or "none"
    expected_cuda_version = os.environ["MODOFORGE_BASE_CUDA_VERSION"]
    if actual_cuda_version != expected_cuda_version:
        raise AssertionError(
            f"cuda_version: actual={actual_cuda_version} expected={expected_cuda_version}"
        )

    actual_cuda_tag = "cu" + torch.version.cuda.replace(".", "") if torch.version.cuda else "cpu"
    expected_cuda_tag = os.environ["MODOFORGE_BASE_CUDA_TAG"]
    if actual_cuda_tag != expected_cuda_tag:
        raise AssertionError(f"cuda_tag: actual={actual_cuda_tag} expected={expected_cuda_tag}")

    array = numpy.zeros(1, dtype=numpy.float32)
    if torch.from_numpy(array).numpy()[0] != 0:
        raise AssertionError("torch/numpy interop check failed")

    torch_ver = meta.version("torch")
    return (
        f"Verified {sys.executable}: py={py_ver} torch={torch_ver} "
        f"vllm={actual_vllm} cuda={actual_cuda_tag}"
    )


def main() -> int:
    print(verify())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
