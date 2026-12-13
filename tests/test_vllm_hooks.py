"""Unit tests for per-tag vLLM build hooks under ``scripts/vllm-hooks/``."""

from __future__ import annotations

import base64
import csv
import hashlib
import importlib.util
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
HOOK_SCRIPT = REPO_ROOT / "scripts/vllm-hooks/vllm-openai-v0.30.0.py"


def _load_hook():
    spec = importlib.util.spec_from_file_location("modoforge_vllm_hook_030", HOOK_SCRIPT)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


HOOK = _load_hook()


def _write_dist(site: Path, dist_info_name: str, metadata: str) -> Path:
    dist_info = site / dist_info_name
    dist_info.mkdir(parents=True, exist_ok=True)
    data = metadata.encode("utf-8")
    (dist_info / "METADATA").write_bytes(data)
    digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode("ascii")
    (dist_info / "RECORD").write_text(
        f"{dist_info_name}/METADATA,sha256={digest},{len(data)}\n"
        f"{dist_info_name}/RECORD,,\n",
        encoding="utf-8",
    )
    return dist_info


class VllmOpenai030HookTest(unittest.TestCase):
    def test_patches_torch_nccl_header_and_updates_record(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            site = Path(tmp)
            torch_dist = _write_dist(
                site,
                "torch-2.13.0+cu130.dist-info",
                "Metadata-Version: 2.4\n"
                "Name: torch\n"
                "Version: 2.13.0+cu130\n"
                'Requires-Dist: nvidia-nccl-cu13==2.29.7; platform_system == "Linux"\n'
                "\n"
                'Body stays untouched: Requires-Dist: nvidia-nccl-cu13==2.29.7; platform_system == "Linux"\n',
            )
            _write_dist(
                site,
                "nvidia_nccl_cu13-2.30.7.dist-info",
                "Metadata-Version: 2.4\nName: nvidia-nccl-cu13\nVersion: 2.30.7\n",
            )

            patched = HOOK.patch_torch_nccl_metadata(search_paths=[str(site)])
            self.assertEqual(patched, torch_dist / "METADATA")

            updated = patched.read_bytes()
            text = updated.decode("utf-8")
            self.assertIn('Requires-Dist: nvidia-nccl-cu13==2.30.7; platform_system == "Linux"\n', text)
            self.assertTrue(
                text.endswith(
                    '\nBody stays untouched: Requires-Dist: nvidia-nccl-cu13==2.29.7; platform_system == "Linux"\n'
                )
            )

            digest = base64.urlsafe_b64encode(hashlib.sha256(updated).digest()).rstrip(b"=").decode("ascii")
            with (torch_dist / "RECORD").open("r", encoding="utf-8", newline="") as stream:
                rows = list(csv.reader(stream))
            self.assertEqual(
                rows[0],
                ["torch-2.13.0+cu130.dist-info/METADATA", f"sha256={digest}", str(len(updated))],
            )

    def test_fails_on_unexpected_versions_or_missing_header(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            site = Path(tmp)
            _write_dist(
                site,
                "torch-2.13.0+cu130.dist-info",
                "Metadata-Version: 2.4\nName: torch\nVersion: 2.13.0+cu130\n",
            )
            _write_dist(
                site,
                "nvidia_nccl_cu13-2.29.7.dist-info",
                "Metadata-Version: 2.4\nName: nvidia-nccl-cu13\nVersion: 2.29.7\n",
            )
            with self.assertRaisesRegex(AssertionError, "expected nvidia-nccl-cu13==2.30.7"):
                HOOK.patch_torch_nccl_metadata(search_paths=[str(site)])

        with tempfile.TemporaryDirectory() as tmp:
            site = Path(tmp)
            _write_dist(
                site,
                "torch-2.13.0+cu130.dist-info",
                "Metadata-Version: 2.4\nName: torch\nVersion: 2.13.0+cu130\n",
            )
            _write_dist(
                site,
                "nvidia_nccl_cu13-2.30.7.dist-info",
                "Metadata-Version: 2.4\nName: nvidia-nccl-cu13\nVersion: 2.30.7\n",
            )
            with self.assertRaisesRegex(AssertionError, "expected exactly 1"):
                HOOK.patch_torch_nccl_metadata(search_paths=[str(site)])


if __name__ == "__main__":
    unittest.main()
