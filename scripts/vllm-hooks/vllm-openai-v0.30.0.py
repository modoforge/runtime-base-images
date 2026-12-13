#!/usr/bin/env python3
"""Build-time metadata hook for ``vllm-openai-v0.30.0``.

Why this hook exists:
  Upstream ``vllm/vllm-openai:v0.30.0`` upgrades ``nvidia-nccl-cu13`` from
  ``2.29.7`` to ``2.30.7`` via ``UV_OVERRIDE=/etc/uv-overrides.txt`` (DeepEPv2
  GIN requires NCCL >= 2.30.4), without updating ``torch-2.13.0+cu130``'s
  ``.dist-info/METADATA``.

  Downstream ModoForge runtimes install third-party packages with standard
  ``pip install --constraint`` and freeze base packages. Because ``pip`` does
  not honor ``UV_OVERRIDE``, any runtime whose dependency graph touches
  ``torch`` or ``vllm`` fails with ``ResolutionImpossible``.

What this hook does:
  Rewrites the single conflicting ``Requires-Dist`` header in ``torch``'s
  ``METADATA`` from ``2.29.7`` to ``2.30.7`` and updates the matching
  ``METADATA`` hash/size row in ``RECORD``. Package code is never modified.
  Delete this file when ``vllm-openai-v0.30.0`` is retired.
"""

from __future__ import annotations

import base64
import csv
import hashlib
import importlib.metadata as meta
import io
from pathlib import Path

EXPECTED_TORCH_VERSION = "2.13.0+cu130"
EXPECTED_NCCL_VERSION = "2.30.7"
OLD_REQUIRES_LINE = 'Requires-Dist: nvidia-nccl-cu13==2.29.7; platform_system == "Linux"'
NEW_REQUIRES_LINE = f'Requires-Dist: nvidia-nccl-cu13=={EXPECTED_NCCL_VERSION}; platform_system == "Linux"'


def _update_record(dist_info: Path, metadata_bytes: bytes) -> None:
    """Keep PEP 376 RECORD hash and byte size consistent with updated METADATA."""
    record_path = dist_info / "RECORD"
    if not record_path.is_file():
        return

    raw = record_path.read_text(encoding="utf-8")
    eol = "\r\n" if "\r\n" in raw else "\n"
    digest = base64.urlsafe_b64encode(hashlib.sha256(metadata_bytes).digest()).rstrip(b"=").decode("ascii")
    target = f"{dist_info.name}/METADATA"

    rows = list(csv.reader(io.StringIO(raw)))
    for row in rows:
        if row and row[0] in (target, "METADATA"):
            row[:] = [row[0], f"sha256={digest}", str(len(metadata_bytes))]

    out = io.StringIO()
    csv.writer(out, lineterminator=eol).writerows(rows)
    record_path.write_bytes(out.getvalue().encode("utf-8"))


def patch_torch_nccl_metadata(search_paths: list[str] | None = None) -> Path:
    """Patch torch 2.13.0+cu130 METADATA to match installed nvidia-nccl-cu13 2.30.7."""
    dists = list(meta.distributions() if search_paths is None else meta.distributions(path=search_paths))
    by_name = {d.metadata["Name"]: d for d in dists if d.metadata.get("Name")}

    torch_dist = by_name.get("torch")
    nccl_dist = by_name.get("nvidia-nccl-cu13")
    if torch_dist is None or torch_dist.version != EXPECTED_TORCH_VERSION:
        actual = None if torch_dist is None else torch_dist.version
        raise AssertionError(f"expected torch=={EXPECTED_TORCH_VERSION}, got {actual!r}")
    if nccl_dist is None or nccl_dist.version != EXPECTED_NCCL_VERSION:
        actual = None if nccl_dist is None else nccl_dist.version
        raise AssertionError(f"expected nvidia-nccl-cu13=={EXPECTED_NCCL_VERSION}, got {actual!r}")

    dist_info = getattr(torch_dist, "_path", None)
    if not isinstance(dist_info, Path) or not (dist_info / "METADATA").is_file():
        raise AssertionError(f"cannot locate torch METADATA under {dist_info!r}")

    metadata_path = dist_info / "METADATA"
    text = metadata_path.read_text(encoding="utf-8")
    # Restrict replacement to RFC 822 headers so the long description body is untouched.
    sep = "\r\n\r\n" if "\r\n\r\n" in text else "\n\n"
    headers, found_sep, body = text.partition(sep)

    lines = headers.splitlines(keepends=True)
    matches = [i for i, line in enumerate(lines) if line.rstrip("\r\n") == OLD_REQUIRES_LINE]
    if len(matches) != 1:
        raise AssertionError(
            f"expected exactly 1 {OLD_REQUIRES_LINE!r} header in {metadata_path}, found {len(matches)}"
        )

    idx = matches[0]
    eol = "\r\n" if lines[idx].endswith("\r\n") else "\n"
    lines[idx] = NEW_REQUIRES_LINE + eol

    new_bytes = ("".join(lines) + found_sep + body).encode("utf-8")
    metadata_path.write_bytes(new_bytes)
    _update_record(dist_info, new_bytes)
    return metadata_path


def main() -> int:
    path = patch_torch_nccl_metadata()
    print(f"Patched {path}: {OLD_REQUIRES_LINE} -> {NEW_REQUIRES_LINE}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
