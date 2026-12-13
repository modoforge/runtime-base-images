"""Unit tests for ``scripts/verify-vllm.py`` using stdlib unittest."""

from __future__ import annotations

import importlib.metadata as meta
import importlib.util
import os
import sys
import types
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[1]
VERIFY_SCRIPT = REPO_ROOT / "scripts/verify-vllm.py"


def _load_verify_module():
    spec = importlib.util.spec_from_file_location("modoforge_verify_vllm", VERIFY_SCRIPT)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


VERIFY_VLLM = _load_verify_module()


class _FakeTensor:
    def __init__(self, arr) -> None:
        self._arr = arr

    def numpy(self):
        return self._arr


class VerifyVllmTest(unittest.TestCase):
    def setUp(self) -> None:
        py_ver = f"{sys.version_info.major}.{sys.version_info.minor}"
        self.base_env = {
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
        self.installed = {
            "numpy": "2.2.6",
            "torch": "2.10.0+cu128",
            "torchaudio": "2.10.0+cu128",
            "torchvision": "0.25.0+cu128",
            "triton": "3.6.0",
            "vllm": "0.17.1+hpdparsing",
        }
        self.fake_numpy = types.ModuleType("numpy")
        self.fake_numpy.float32 = float
        self.fake_numpy.zeros = lambda n, dtype=None: [0] * n

        self.fake_torch = types.ModuleType("torch")
        self.fake_torch.version = types.SimpleNamespace(cuda="12.8")
        self.fake_torch.from_numpy = lambda arr: _FakeTensor(arr)

    def _fake_version(self, name: str) -> str:
        if name not in self.installed:
            raise meta.PackageNotFoundError(name)
        return self.installed[name]

    def _run_verify(self, **overrides: str) -> str:
        env = {
            key: value
            for key, value in os.environ.items()
            if key not in ("VIRTUAL_ENV", "CONDA_PREFIX", "UV_PROJECT_ENVIRONMENT", "PYTHONHOME", "PYTHONPATH")
        }
        env.update(self.base_env)
        env.update(overrides)
        with (
            mock.patch.object(meta, "version", side_effect=self._fake_version),
            mock.patch.dict(sys.modules, {"numpy": self.fake_numpy, "torch": self.fake_torch}),
            mock.patch.dict(os.environ, env, clear=True),
        ):
            return VERIFY_VLLM.verify()

    def test_valid_environment_and_matching_pointer_vars(self) -> None:
        summary = self._run_verify()
        self.assertIn("vllm=0.17.1+hpdparsing", summary)
        self.assertIn("cuda=cu128", summary)

        for key in ("VIRTUAL_ENV", "CONDA_PREFIX", "UV_PROJECT_ENVIRONMENT"):
            with self.subTest(pointer_var=key):
                result = self._run_verify(
                    MODOFORGE_BASE_PYTHON_PREFIX=f"{sys.prefix}/",
                    **{key: sys.prefix},
                )
                self.assertIn("vllm=0.17.1+hpdparsing", result)

    def test_invalid_metadata_and_environment_overrides_fail(self) -> None:
        cases = (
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
        )
        for key, bad_val, expected_msg in cases:
            with self.subTest(key=key, bad_val=bad_val):
                with self.assertRaisesRegex(AssertionError, expected_msg):
                    self._run_verify(**{key: bad_val})

    def test_system_python_without_declared_prefix_rejects_pointer_vars(self) -> None:
        with mock.patch.object(sys, "prefix", sys.base_prefix):
            summary = self._run_verify(MODOFORGE_BASE_PYTHON_PREFIX="")
            self.assertIn("vllm=0.17.1+hpdparsing", summary)
            for key in ("VIRTUAL_ENV", "CONDA_PREFIX", "UV_PROJECT_ENVIRONMENT"):
                with self.subTest(pointer_var=key):
                    with self.assertRaisesRegex(
                        AssertionError,
                        f"{key}: must not be set without MODOFORGE_BASE_PYTHON_PREFIX",
                    ):
                        self._run_verify(MODOFORGE_BASE_PYTHON_PREFIX="", **{key: sys.base_prefix})

    def test_broken_torch_numpy_interop_fails(self) -> None:
        self.fake_torch.from_numpy = lambda arr: _FakeTensor([1])
        with self.assertRaisesRegex(AssertionError, "interop"):
            self._run_verify()


if __name__ == "__main__":
    unittest.main()
