"""Unit tests for ``scripts/sync-uv-overrides.py`` using stdlib unittest."""

from __future__ import annotations

import base64
import csv
import hashlib
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
SYNC_SCRIPT = REPO_ROOT / "scripts/sync-uv-overrides.py"


def _load_sync_module():
    spec = importlib.util.spec_from_file_location("modoforge_sync_uv_overrides", SYNC_SCRIPT)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


SYNC_UV = _load_sync_module()


def _pep376_digest(data: bytes) -> tuple[str, str]:
    digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode("ascii")
    return f"sha256={digest}", str(len(data))


def _write_dist(
    site_packages: Path,
    dist_info_name: str,
    metadata_text: str,
    *,
    with_record: bool = True,
    record_eol: str = "\n",
) -> Path:
    dist_info = site_packages / dist_info_name
    dist_info.mkdir(parents=True, exist_ok=True)
    metadata_bytes = metadata_text.encode("utf-8")
    (dist_info / "METADATA").write_bytes(metadata_bytes)
    if with_record:
        digest, size = _pep376_digest(metadata_bytes)
        record_lines = [
            f"{dist_info_name}/METADATA,{digest},{size}",
            f"{dist_info_name}/WHEEL,sha256=dummy,12",
            f"{dist_info_name}/RECORD,,",
        ]
        (dist_info / "RECORD").write_bytes((record_eol.join(record_lines) + record_eol).encode("utf-8"))
    return dist_info


class SyncUvOverridesTest(unittest.TestCase):
    def test_noop_when_uv_override_unset_or_empty(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            site = Path(tmp) / "site-packages"
            dist_info = _write_dist(
                site,
                "torch-2.13.0+cu130.dist-info",
                "Metadata-Version: 2.4\nName: torch\nVersion: 2.13.0+cu130\n"
                "Requires-Dist: nvidia-nccl-cu13==2.29.7\n",
            )
            before = (dist_info / "METADATA").read_bytes()
            self.assertEqual(SYNC_UV.sync_uv_overrides(raw_env="", search_paths=[str(site)]), [])
            self.assertEqual(
                SYNC_UV.sync_uv_overrides(check_only=True, raw_env="   ", search_paths=[str(site)]),
                [],
            )
            self.assertEqual((dist_info / "METADATA").read_bytes(), before)

    def test_reconciles_conflicting_requires_dist_and_updates_record(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            site = root / "site-packages"
            override_file = root / "uv-overrides.txt"
            override_file.write_text(
                "# DeepEPv2 GIN requires NCCL >= 2.30.4\n"
                "Nvidia_NCCL_CU13==2.30.7  # inline comment\n"
                "uninstalled-optional-pkg==1.0.0\n",
                encoding="utf-8",
            )

            other_os = "Windows" if sys.platform != "win32" else "Linux"
            torch_metadata = (
                "Metadata-Version: 2.4\n"
                "Name: torch\n"
                "Version: 2.13.0+cu130\n"
                "Requires-Dist: filelock\n"
                "Requires-Dist: nvidia-nccl-cu13==2.29.7; python_version >= \"3.10\"\n"
                f"Requires-Dist: nvidia-nccl-cu13==2.29.7; platform_system == \"{other_os}\"\n"
                "Requires-Dist: nvidia-nccl-cu13==2.29.7; extra == \"dev\"\n"
                "\n"
                "Body must stay untouched even if it contains:\n"
                "Requires-Dist: nvidia-nccl-cu13==2.29.7\n"
            )
            torch_dist = _write_dist(site, "torch-2.13.0+cu130.dist-info", torch_metadata)
            _write_dist(
                site,
                "nvidia_nccl_cu13-2.30.7.dist-info",
                "Metadata-Version: 2.4\nName: nvidia-nccl-cu13\nVersion: 2.30.7\n",
            )

            # Pre-sync check must fail on the unreconciled conflict.
            with self.assertRaisesRegex(AssertionError, "unreconciled UV_OVERRIDE metadata conflicts"):
                SYNC_UV.sync_uv_overrides(
                    check_only=True,
                    raw_env=str(override_file),
                    search_paths=[str(site)],
                )

            rewrites = SYNC_UV.sync_uv_overrides(
                raw_env=str(override_file),
                search_paths=[str(site)],
            )
            self.assertEqual(len(rewrites), 1)
            self.assertEqual(rewrites[0].distribution, "torch")
            self.assertEqual(
                rewrites[0].after,
                'nvidia-nccl-cu13==2.30.7; python_version >= "3.10"',
            )

            updated_bytes = (torch_dist / "METADATA").read_bytes()
            updated_text = updated_bytes.decode("utf-8")
            self.assertIn(
                'Requires-Dist: nvidia-nccl-cu13==2.30.7; python_version >= "3.10"\n',
                updated_text,
            )
            # Non-matching platform marker, optional extra, and body remain unchanged.
            self.assertIn(
                f'Requires-Dist: nvidia-nccl-cu13==2.29.7; platform_system == "{other_os}"\n',
                updated_text,
            )
            self.assertIn(
                'Requires-Dist: nvidia-nccl-cu13==2.29.7; extra == "dev"\n',
                updated_text,
            )
            self.assertTrue(
                updated_text.endswith(
                    "\nBody must stay untouched even if it contains:\n"
                    "Requires-Dist: nvidia-nccl-cu13==2.29.7\n"
                )
            )

            # RECORD hash and size for METADATA must match the updated file.
            expected_hash, expected_size = _pep376_digest(updated_bytes)
            with (torch_dist / "RECORD").open("r", encoding="utf-8", newline="") as stream:
                rows = list(csv.reader(stream))
            self.assertEqual(rows[0], ["torch-2.13.0+cu130.dist-info/METADATA", expected_hash, expected_size])
            self.assertEqual(rows[1], ["torch-2.13.0+cu130.dist-info/WHEEL", "sha256=dummy", "12"])

            # Post-sync check passes and running sync again is a strict no-op.
            self.assertEqual(
                SYNC_UV.sync_uv_overrides(
                    check_only=True,
                    raw_env=str(override_file),
                    search_paths=[str(site)],
                ),
                [],
            )
            self.assertEqual(
                SYNC_UV.sync_uv_overrides(
                    raw_env=str(override_file),
                    search_paths=[str(site)],
                ),
                [],
            )

    def test_handles_folded_headers_crlf_and_multiple_override_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            site = root / "site-packages"
            f1 = root / "first.txt"
            f2 = root / "second.txt"
            f1.write_text("nvidia-nccl-cu13\\\n  ==2.30.7\n", encoding="utf-8")
            f2.write_text("# comment only\n", encoding="utf-8")

            crlf_metadata = (
                "Metadata-Version: 2.4\r\n"
                "Name: torch\r\n"
                "Version: 2.13.0+cu130\r\n"
                "Requires-Dist: nvidia-nccl-cu13[extra1]\r\n"
                " (==2.29.7)\r\n"
                "\r\n"
                "Description\r\n"
            )
            torch_dist = _write_dist(
                site,
                "torch-2.13.0+cu130.dist-info",
                crlf_metadata,
                record_eol="\r\n",
            )
            _write_dist(
                site,
                "nvidia_nccl_cu13-2.30.7.dist-info",
                "Metadata-Version: 2.4\nName: nvidia-nccl-cu13\nVersion: 2.30.7\n",
            )

            rewrites = SYNC_UV.sync_uv_overrides(
                raw_env=f"{f1} {f2}",
                search_paths=[str(site)],
            )
            self.assertEqual(len(rewrites), 1)
            self.assertEqual(rewrites[0].after, "nvidia-nccl-cu13[extra1]==2.30.7")
            self.assertIn(
                b"Requires-Dist: nvidia-nccl-cu13[extra1]==2.30.7\r\n\r\nDescription\r\n",
                (torch_dist / "METADATA").read_bytes(),
            )
            SYNC_UV.sync_uv_overrides(
                check_only=True,
                raw_env=f"{f1} {f2}",
                search_paths=[str(site)],
            )

    def test_check_only_detects_stale_record_digest(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            site = root / "site-packages"
            override_file = root / "uv-overrides.txt"
            override_file.write_text("nvidia-nccl-cu13==2.30.7\n", encoding="utf-8")

            torch_dist = _write_dist(
                site,
                "torch-2.13.0+cu130.dist-info",
                "Metadata-Version: 2.4\nName: torch\nVersion: 2.13.0+cu130\n"
                "Requires-Dist: nvidia-nccl-cu13==2.30.7\n",
            )
            _write_dist(
                site,
                "nvidia_nccl_cu13-2.30.7.dist-info",
                "Metadata-Version: 2.4\nName: nvidia-nccl-cu13\nVersion: 2.30.7\n",
            )
            (torch_dist / "RECORD").write_text(
                "torch-2.13.0+cu130.dist-info/METADATA,sha256=stale,1\n"
                "torch-2.13.0+cu130.dist-info/RECORD,,\n",
                encoding="utf-8",
            )

            with self.assertRaisesRegex(AssertionError, "METADATA entry out of sync"):
                SYNC_UV.sync_uv_overrides(
                    check_only=True,
                    raw_env=str(override_file),
                    search_paths=[str(site)],
                )

    def test_validation_errors_fail_loudly(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            site = root / "site-packages"
            _write_dist(
                site,
                "nvidia_nccl_cu13-2.29.7.dist-info",
                "Metadata-Version: 2.4\nName: nvidia-nccl-cu13\nVersion: 2.29.7\n",
            )

            # Missing override file.
            with self.assertRaisesRegex(AssertionError, "does not exist"):
                SYNC_UV.sync_uv_overrides(raw_env=str(root / "missing.txt"), search_paths=[str(site)])

            # Unsupported pip option inside override file.
            bad_opt = root / "bad-opt.txt"
            bad_opt.write_text("-r other.txt\n", encoding="utf-8")
            with self.assertRaisesRegex(AssertionError, "unsupported option"):
                SYNC_UV.sync_uv_overrides(raw_env=str(bad_opt), search_paths=[str(site)])

            # Installed package violates its own UV_OVERRIDE declaration.
            mismatch = root / "mismatch.txt"
            mismatch.write_text("nvidia-nccl-cu13==2.30.7\n", encoding="utf-8")
            with self.assertRaisesRegex(AssertionError, "does not satisfy UV_OVERRIDE"):
                SYNC_UV.sync_uv_overrides(raw_env=str(mismatch), search_paths=[str(site)])


if __name__ == "__main__":
    unittest.main()
