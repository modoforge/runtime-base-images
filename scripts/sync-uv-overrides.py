#!/usr/bin/env python3
"""Reconcile installed .dist-info metadata with upstream UV_OVERRIDE files.

Why this exists:
  Upstream vLLM images (such as ``vllm/vllm-openai:v0.30.0``) use
  ``uv pip install --override`` (via ``ENV UV_OVERRIDE=/etc/uv-overrides.txt``)
  to replace a transitive CUDA library like ``nvidia-nccl-cu13`` without
  rewriting the parent wheel's ``Requires-Dist`` header (for example, PyTorch
  still declares ``nvidia-nccl-cu13==2.29.7`` while ``2.30.7`` is installed).

  Downstream ModoForge runtime images install third-party dependencies with
  standard ``pip install --constraint`` and freeze all base-image packages.
  Because ``pip`` has no ``--override`` semantics, any runtime that touches
  ``torch`` or ``vllm`` in its dependency graph fails with
  ``ResolutionImpossible`` on the contradictory ``Requires-Dist`` header.

What this script does (and does not do):
  - When ``UV_OVERRIDE`` is unset or empty, it is a strict no-op.
  - When ``UV_OVERRIDE`` is set, it verifies that every installed overridden
    package satisfies the upstream override declaration, then rewrites only
    conflicting active ``Requires-Dist`` headers inside installed
    ``.dist-info/METADATA`` files to match the installed version and updates
    the corresponding ``METADATA`` digest/size row in ``.dist-info/RECORD``.
  - It never modifies package code or other headers/body text in ``METADATA``,
    and leaves ``UV_OVERRIDE`` intact for ``uv`` callers and post-sync checks.
"""

from __future__ import annotations

import argparse
import base64
import csv
import hashlib
import importlib.metadata as meta
import io
import os
import re
import shlex
from dataclasses import dataclass
from pathlib import Path

try:
    from packaging.requirements import Requirement
    from packaging.utils import canonicalize_name
except ImportError:
    from pip._vendor.packaging.requirements import Requirement
    from pip._vendor.packaging.utils import canonicalize_name

_INLINE_COMMENT_RE = re.compile(r"\s+#.*$")


@dataclass(frozen=True)
class MetadataRewrite:
    """One conflicting Requires-Dist header rewritten to match UV_OVERRIDE."""

    distribution: str
    distribution_version: str
    metadata_path: Path
    before: str
    after: str


def _parse_override_file(path: Path) -> list[Requirement]:
    """Parse a uv override requirements file into active PEP 508 requirements."""
    if not path.is_file():
        raise AssertionError(f"UV_OVERRIDE file does not exist: {path}")

    requirements: list[Requirement] = []
    logical_lines: list[tuple[int, str]] = []
    buffer = ""
    start_line = 0

    for lineno, raw_line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        stripped = raw_line.strip()
        if not buffer:
            if not stripped or stripped.startswith("#"):
                continue
            start_line = lineno
        if stripped.endswith("\\"):
            buffer += stripped[:-1] + " "
            continue
        logical_lines.append((start_line, (buffer + stripped).strip()))
        buffer = ""

    if buffer.strip():
        logical_lines.append((start_line, buffer.strip()))

    for lineno, line in logical_lines:
        cleaned = _INLINE_COMMENT_RE.sub("", line).strip()
        if not cleaned or cleaned.startswith("#"):
            continue
        if cleaned.startswith("-"):
            raise AssertionError(
                f"{path}:{lineno}: unsupported option in UV_OVERRIDE file: {cleaned!r}"
            )
        try:
            req = Requirement(cleaned)
        except Exception as exc:
            raise AssertionError(
                f"{path}:{lineno}: invalid requirement in UV_OVERRIDE file: {cleaned!r}"
            ) from exc
        if req.marker is not None and not req.marker.evaluate():
            continue
        requirements.append(req)

    return requirements


def load_uv_overrides(raw_env: str | None = None) -> dict[str, list[Requirement]]:
    """Load active override requirements from the UV_OVERRIDE environment variable."""
    value = os.environ.get("UV_OVERRIDE", "") if raw_env is None else raw_env
    value = value.strip()
    if not value:
        return {}

    grouped: dict[str, list[Requirement]] = {}
    for token in shlex.split(value):
        for req in _parse_override_file(Path(token)):
            grouped.setdefault(canonicalize_name(req.name), []).append(req)
    return grouped


def _iter_distributions(search_paths: list[str] | None = None):
    if search_paths is None:
        return list(meta.distributions())
    return list(meta.distributions(path=search_paths))


def resolve_installed_overrides(
    overrides: dict[str, list[Requirement]],
    distributions: list[meta.Distribution],
) -> dict[str, str]:
    """Return {canonical_name: installed_version} for installed overridden packages.

    Raises AssertionError if an installed package violates its own UV_OVERRIDE entry.
    """
    installed: dict[str, str] = {}
    for dist in distributions:
        name = dist.metadata.get("Name")
        if name:
            installed.setdefault(canonicalize_name(name), dist.version)

    resolved: dict[str, str] = {}
    for pkg, reqs in overrides.items():
        if pkg not in installed:
            continue
        actual = installed[pkg]
        for req in reqs:
            if req.specifier and not req.specifier.contains(actual, prereleases=True):
                raise AssertionError(
                    f"installed {pkg}=={actual} does not satisfy UV_OVERRIDE entry {str(req)!r}"
                )
        resolved[pkg] = actual
    return resolved


def _format_reconciled_requirement(req: Requirement, installed_version: str) -> str:
    """Build a PEP 508 requirement pinned to the installed override version.

    Preserves the original package name casing, extras, and environment marker
    so only the conflicting version specifier changes.
    """
    extras = f"[{','.join(sorted(req.extras))}]" if req.extras else ""
    marker = f"; {req.marker}" if req.marker is not None else ""
    return f"{req.name}{extras}=={installed_version}{marker}"


def _split_metadata_headers_and_body(text: str) -> tuple[list[list[str]], str]:
    """Split PEP 566 METADATA into logical header line-groups and untouched body."""
    lines = text.splitlines(keepends=True)
    header_lines: list[str] = []
    body_start = len(lines)
    for idx, line in enumerate(lines):
        if line in ("\n", "\r\n", ""):
            body_start = idx
            break
        header_lines.append(line)

    # Folded RFC 822 headers continue on subsequent lines starting with space/tab.
    groups: list[list[str]] = []
    for line in header_lines:
        if line[:1] in (" ", "\t") and groups:
            groups[-1].append(line)
        else:
            groups.append([line])

    body = "".join(lines[body_start:])
    return groups, body


def _reconcile_metadata_text(
    text: str,
    installed_overrides: dict[str, str],
    *,
    dist_name: str,
    dist_version: str,
    metadata_path: Path,
) -> tuple[str, list[MetadataRewrite], bool]:
    """Return (new_text, rewrites, mentions_overridden_pkg) for one METADATA file."""
    groups, body = _split_metadata_headers_and_body(text)
    rewrites: list[MetadataRewrite] = []
    mentions_overridden = False
    new_groups: list[list[str]] = []

    for group in groups:
        first_line = group[0]
        header_name, sep, first_value = first_line.partition(":")
        if not sep or header_name.lower() != "requires-dist":
            new_groups.append(group)
            continue

        unfolded_value = " ".join(
            part.strip() for part in (first_value, *group[1:]) if part.strip()
        )
        try:
            req = Requirement(unfolded_value)
        except Exception:
            new_groups.append(group)
            continue

        pkg = canonicalize_name(req.name)
        if pkg not in installed_overrides:
            new_groups.append(group)
            continue

        # Default marker evaluation uses extra="", so optional extras and
        # non-matching platform markers are left untouched.
        if req.marker is not None and not req.marker.evaluate():
            new_groups.append(group)
            continue

        mentions_overridden = True
        installed_version = installed_overrides[pkg]
        if req.url is None and req.specifier.contains(installed_version, prereleases=True):
            new_groups.append(group)
            continue

        eol = "\r\n" if first_line.endswith("\r\n") else "\n"
        reconciled_value = _format_reconciled_requirement(req, installed_version)
        rewrites.append(
            MetadataRewrite(
                distribution=dist_name,
                distribution_version=dist_version,
                metadata_path=metadata_path,
                before=unfolded_value,
                after=reconciled_value,
            )
        )
        new_groups.append([f"{header_name}: {reconciled_value}{eol}"])

    new_text = "".join("".join(group) for group in new_groups) + body
    return new_text, rewrites, mentions_overridden


def _pep376_record_digest(content: bytes) -> tuple[str, str]:
    """Compute PEP 376 (sha256=<urlsafe-b64-no-pad>, byte_size) for RECORD."""
    digest = base64.urlsafe_b64encode(hashlib.sha256(content).digest()).rstrip(b"=").decode("ascii")
    return f"sha256={digest}", str(len(content))


def _update_record_file(dist_info_dir: Path, metadata_bytes: bytes) -> None:
    """Update the METADATA digest and size entry in .dist-info/RECORD if present."""
    record_path = dist_info_dir / "RECORD"
    if not record_path.is_file():
        return

    raw = record_path.read_text(encoding="utf-8")
    eol = "\r\n" if "\r\n" in raw else "\n"
    expected_hash, expected_size = _pep376_record_digest(metadata_bytes)
    target_rel = f"{dist_info_dir.name}/METADATA"

    rows = list(csv.reader(io.StringIO(raw)))
    updated = False
    for row in rows:
        if row and row[0] in (target_rel, "METADATA"):
            while len(row) < 3:
                row.append("")
            row[1] = expected_hash
            row[2] = expected_size
            updated = True

    if not updated:
        return

    output = io.StringIO()
    writer = csv.writer(output, lineterminator=eol)
    writer.writerows(rows)
    record_path.write_bytes(output.getvalue().encode("utf-8"))


def _verify_record_file(dist_info_dir: Path, metadata_bytes: bytes) -> None:
    """Verify RECORD's METADATA hash/size match disk when a METADATA entry exists."""
    record_path = dist_info_dir / "RECORD"
    if not record_path.is_file():
        return

    expected_hash, expected_size = _pep376_record_digest(metadata_bytes)
    target_rel = f"{dist_info_dir.name}/METADATA"

    with record_path.open("r", encoding="utf-8", newline="") as stream:
        for row in csv.reader(stream):
            if row and row[0] in (target_rel, "METADATA"):
                actual_hash = row[1] if len(row) > 1 else ""
                actual_size = row[2] if len(row) > 2 else ""
                if actual_hash != expected_hash or actual_size != expected_size:
                    raise AssertionError(
                        f"{record_path}: METADATA entry out of sync "
                        f"(record={actual_hash!r}/{actual_size!r}, "
                        f"expected={expected_hash!r}/{expected_size!r})"
                    )


def sync_uv_overrides(
    *,
    check_only: bool = False,
    raw_env: str | None = None,
    search_paths: list[str] | None = None,
) -> list[MetadataRewrite]:
    """Reconcile (or verify with check_only=True) installed metadata against UV_OVERRIDE."""
    overrides = load_uv_overrides(raw_env=raw_env)
    if not overrides:
        return []

    distributions = _iter_distributions(search_paths=search_paths)
    installed_overrides = resolve_installed_overrides(overrides, distributions)
    if not installed_overrides:
        return []

    all_rewrites: list[MetadataRewrite] = []
    seen_metadata_paths: set[Path] = set()

    for dist in distributions:
        dist_path = getattr(dist, "_path", None)
        if not isinstance(dist_path, Path) or not dist_path.is_dir():
            continue
        metadata_path = dist_path / "METADATA"
        if not metadata_path.is_file():
            continue
        resolved_path = metadata_path.resolve()
        if resolved_path in seen_metadata_paths:
            continue
        seen_metadata_paths.add(resolved_path)

        dist_name = dist.metadata.get("Name") or dist_path.name
        original_bytes = metadata_path.read_bytes()
        original_text = original_bytes.decode("utf-8")

        new_text, rewrites, mentions_overridden = _reconcile_metadata_text(
            original_text,
            installed_overrides,
            dist_name=dist_name,
            dist_version=dist.version,
            metadata_path=metadata_path,
        )

        if check_only:
            if rewrites:
                details = "; ".join(
                    f"{item.distribution}=={item.distribution_version}: "
                    f"{item.before!r} -> {item.after!r}"
                    for item in rewrites
                )
                raise AssertionError(f"unreconciled UV_OVERRIDE metadata conflicts: {details}")
            if mentions_overridden:
                _verify_record_file(dist_path, original_bytes)
            continue

        if rewrites:
            new_bytes = new_text.encode("utf-8")
            metadata_path.write_bytes(new_bytes)
            _update_record_file(dist_path, new_bytes)
            all_rewrites.extend(rewrites)

    return all_rewrites


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--check",
        action="store_true",
        help="Read-only check that installed metadata and RECORD match UV_OVERRIDE.",
    )
    args = parser.parse_args(argv)

    rewrites = sync_uv_overrides(check_only=args.check)
    if args.check:
        if os.environ.get("UV_OVERRIDE", "").strip():
            print("Verified UV_OVERRIDE metadata consistency.")
        return 0

    for item in rewrites:
        print(
            f"Synced UV_OVERRIDE metadata in {item.distribution}=={item.distribution_version}: "
            f"{item.before} -> {item.after}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
