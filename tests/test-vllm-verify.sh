#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

bash -n scripts/build-vllm.sh
grep -Fq 'RUN --network=none' runtime-base-vllm.dockerfile
grep -Fq 'source=scripts/verify-vllm.py' runtime-base-vllm.dockerfile
grep -Fq '"${MODOFORGE_IMAGE_PYTHON}" -B -E /run/verify-vllm.py' runtime-base-vllm.dockerfile

# Inspect dry-run build and push commands for every declared vLLM row.
export DRY_RUN=1
while IFS= read -r tag; do
  local_cmd="$(make vllm TAG="$tag")"
  push_cmd="$(make push-vllm TAG="$tag")"
  grep -Fq -- "--file $(pwd)/runtime-base-vllm.dockerfile" <<<"$local_cmd"
  grep -Fq -- "--load" <<<"$local_cmd"
  grep -Fq -- "--push" <<<"$push_cmd"
done < <(jq -r '.include[].tag' vllm-matrix.json)

python3 -B - <<'PY'
import importlib.metadata as meta
import importlib.util
import os
import sys
import types
from pathlib import Path

spec = importlib.util.spec_from_file_location("verify_vllm", Path("scripts/verify-vllm.py"))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

py_ver = f"{sys.version_info.major}.{sys.version_info.minor}"

base_env = {
    "MODOFORGE_BASE_PYTHON_VERSION": py_ver,
    "MODOFORGE_BASE_PYTHON_PREFIX": sys.prefix,
    "MODOFORGE_BASE_NUMPY_VERSION": "2.2.6",
    "MODOFORGE_BASE_TORCH_VERSION": "2.10.0",
    "MODOFORGE_BASE_TORCHAUDIO_VERSION": "2.10.0",
    "MODOFORGE_BASE_TORCHVISION_VERSION": "0.25.0",
    "MODOFORGE_BASE_TORCHCODEC_VERSION": "none",
    "MODOFORGE_BASE_TRITON_VERSION": "3.6.0",
    "MODOFORGE_BASE_CUDA_VERSION": "12.8",
    "MODOFORGE_BASE_CUDA_TAG": "cu128",
    "MODOFORGE_BASE_VLLM_VERSION": "0.17.1+hpdparsing",
}

installed = {
    "numpy": "2.2.6",
    "torch": "2.10.0+cu128",
    "torchaudio": "2.10.0+cu128",
    "torchvision": "0.25.0+cu128",
    "triton": "3.6.0",
    "vllm": "0.17.1+hpdparsing",
}

def fake_version(name: str) -> str:
    if name not in installed:
        raise meta.PackageNotFoundError(name)
    return installed[name]

class FakeTensor:
    def __init__(self, arr):
        self._arr = arr
    def numpy(self):
        return self._arr

fake_numpy = types.ModuleType("numpy")
fake_numpy.float32 = float
fake_numpy.zeros = lambda n, dtype=None: [0] * n

fake_torch = types.ModuleType("torch")
fake_torch.version = types.SimpleNamespace(cuda="12.8")
fake_torch.from_numpy = lambda arr: FakeTensor(arr)

orig_version = meta.version
orig_numpy = sys.modules.get("numpy")
orig_torch = sys.modules.get("torch")
orig_env = os.environ.copy()

try:
    meta.version = fake_version
    sys.modules["numpy"] = fake_numpy
    sys.modules["torch"] = fake_torch

    def run_with(**overrides):
        os.environ.clear()
        os.environ.update(orig_env)
        for key in ("VIRTUAL_ENV", "CONDA_PREFIX", "UV_PROJECT_ENVIRONMENT", "PYTHONHOME", "PYTHONPATH"):
            os.environ.pop(key, None)
        os.environ.update(base_env)
        os.environ.update(overrides)
        return mod.verify()

    summary = run_with()
    assert "vllm=0.17.1+hpdparsing" in summary and "cuda=cu128" in summary

    # Matching env pointer vars (including trailing slash) are allowed when MODOFORGE_BASE_PYTHON_PREFIX is declared.
    for key in ("VIRTUAL_ENV", "CONDA_PREFIX", "UV_PROJECT_ENVIRONMENT"):
        assert "vllm=0.17.1+hpdparsing" in run_with(
            MODOFORGE_BASE_PYTHON_PREFIX=sys.prefix + "/",
            **{key: sys.prefix},
        )

    for key, bad_val, expected_msg in (
        ("MODOFORGE_BASE_PYTHON_VERSION", "3.99", "python:"),
        ("MODOFORGE_BASE_PYTHON_PREFIX", "/wrong/venv", "sys.prefix:"),
        ("MODOFORGE_BASE_PYTHON_PREFIX", "relative/venv", "must be absolute"),
        ("VIRTUAL_ENV", "/wrong/venv", "VIRTUAL_ENV:"),
        ("VIRTUAL_ENV", "relative/venv", "VIRTUAL_ENV:"),
        ("CONDA_PREFIX", "/wrong/conda", "CONDA_PREFIX:"),
        ("UV_PROJECT_ENVIRONMENT", "/wrong/uv", "UV_PROJECT_ENVIRONMENT:"),
        ("PYTHONPATH", "/tmp/extra", "PYTHONPATH:"),
        ("PYTHONHOME", "/tmp/home", "PYTHONHOME:"),
        ("MODOFORGE_BASE_NUMPY_VERSION", "1.26.4", "numpy:"),
        ("MODOFORGE_BASE_TORCH_VERSION", "2.9.0", "torch:"),
        ("MODOFORGE_BASE_TORCHCODEC_VERSION", "0.10.0", "torchcodec:"),
        ("MODOFORGE_BASE_VLLM_VERSION", "0.17.1", "vllm:"),
        ("MODOFORGE_BASE_CUDA_VERSION", "13.0", "cuda_version:"),
        ("MODOFORGE_BASE_CUDA_TAG", "cu130", "cuda_tag:"),
    ):
        try:
            run_with(**{key: bad_val})
        except AssertionError as exc:
            assert expected_msg in str(exc), (key, str(exc))
        else:
            raise SystemExit(f"expected AssertionError for {key}={bad_val}")

    # When MODOFORGE_BASE_PYTHON_PREFIX is empty and running system Python, pointer vars must be rejected.
    if os.path.realpath(sys.prefix) == os.path.realpath(sys.base_prefix):
        assert "vllm=0.17.1+hpdparsing" in run_with(MODOFORGE_BASE_PYTHON_PREFIX="")
        for key in ("VIRTUAL_ENV", "CONDA_PREFIX", "UV_PROJECT_ENVIRONMENT"):
            try:
                run_with(MODOFORGE_BASE_PYTHON_PREFIX="", **{key: sys.prefix})
            except AssertionError as exc:
                assert f"{key}: must not be set without MODOFORGE_BASE_PYTHON_PREFIX" in str(exc), (key, str(exc))
            else:
                raise SystemExit(f"expected AssertionError for {key} without MODOFORGE_BASE_PYTHON_PREFIX")

    fake_torch.from_numpy = lambda arr: FakeTensor([1])
    try:
        run_with()
    except AssertionError as exc:
        assert "interop" in str(exc)
    else:
        raise SystemExit("expected AssertionError for broken torch/numpy interop")
finally:
    meta.version = orig_version
    if orig_numpy is None:
        sys.modules.pop("numpy", None)
    else:
        sys.modules["numpy"] = orig_numpy
    if orig_torch is None:
        sys.modules.pop("torch", None)
    else:
        sys.modules["torch"] = orig_torch
    os.environ.clear()
    os.environ.update(orig_env)

print("test-vllm-verify: OK")
PY
