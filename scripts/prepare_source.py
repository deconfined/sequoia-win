#!/usr/bin/env python3
"""Fetch, verify, patch, and archive pinned upstream Sequoia PGP sources.

Also supports exporting normalized JSON metadata from `packages.toml` so
PowerShell build and packaging scripts stay dependency-free.
"""

from __future__ import annotations

import argparse
import io
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tomllib
from pathlib import Path


def run(cmd: list[str], cwd: Path | None = None, capture: bool = False) -> str:
    print(f"+ {' '.join(cmd)}", flush=True)
    res = subprocess.run(
        cmd,
        cwd=str(cwd) if cwd else None,
        check=True,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
    )
    return res.stdout.strip() if capture else ""


def load_manifest(manifest_path: Path) -> dict:
    return tomllib.loads(manifest_path.read_text(encoding="utf-8"))


def find_package(manifest: dict, pkg_id: str) -> dict:
    for pkg in manifest.get("package", []):
        if pkg["id"] == pkg_id:
            return pkg
    raise SystemExit(f"Package {pkg_id!r} not found in manifest.")


def create_source_tarball(
    src_dir: Path,
    tarball_path: Path,
    root_name: str,
    metadata_text: str,
) -> None:
    """Create a reproducible-ish corresponding source tarball (excluding .git)."""
    tarball_path.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(tarball_path, "w:gz") as tf:
        # Include provenance metadata file at the archive root.
        meta_bytes = metadata_text.encode("utf-8")
        meta_info = tarfile.TarInfo(name=f"{root_name}/SEQUOIA_WIN_SOURCE.txt")
        meta_info.size = len(meta_bytes)
        meta_info.mode = 0o644
        tf.addfile(meta_info, io.BytesIO(meta_bytes))

        for path in sorted(src_dir.rglob("*")):
            rel = path.relative_to(src_dir)
            if ".git" in rel.parts:
                continue
            arcname = f"{root_name}/{rel.as_posix()}"
            tf.add(path, arcname=arcname, recursive=False)


def prepare_package(
    manifest_path: Path,
    pkg_id: str,
    work_dir: Path,
    patches_root: Path,
    source_bundle_dir: Path | None,
) -> Path:
    manifest = load_manifest(manifest_path)
    defaults = manifest.get("defaults", {})
    pkg = find_package(manifest, pkg_id)

    pkg_work = work_dir / pkg_id
    src_dir = pkg_work / "src"

    if src_dir.exists():
        # Handle read-only .git files cleanly on Windows.
        def onerror(func, path, _exc_info):
            os.chmod(path, 0o700)
            func(path)

        shutil.rmtree(src_dir, onerror=onerror)

    src_dir.mkdir(parents=True, exist_ok=True)

    tag = pkg["tag"]
    expected_commit = pkg["commit"]
    repo = pkg["repo"]

    # Configure git to preserve LF line endings strictly (required by Sequoia repos/patches).
    run(["git", "init", "-q"], cwd=src_dir)
    run(["git", "config", "core.autocrlf", "false"], cwd=src_dir)
    run(["git", "config", "core.eol", "lf"], cwd=src_dir)
    run(["git", "remote", "add", "origin", repo], cwd=src_dir)

    # Fetch exact pinned tag shallowly.
    refspec = f"refs/tags/{tag}:refs/tags/{tag}"
    run(["git", "fetch", "--depth", "1", "origin", refspec], cwd=src_dir)

    actual_commit = run(["git", "rev-list", "-n", "1", f"refs/tags/{tag}"], cwd=src_dir, capture=True)
    if actual_commit != expected_commit:
        raise SystemExit(
            f"Commit SHA mismatch for {pkg_id} tag {tag!r}!\n"
            f"  Expected: {expected_commit}\n"
            f"  Actual:   {actual_commit}\n"
            "Refusing to build unverified upstream revision."
        )
    print(f"[verified] {pkg_id} {tag} == {actual_commit}", flush=True)

    run(["git", "checkout", "-q", "--detach", actual_commit], cwd=src_dir)

    # Apply ordered patches if present.
    pkg_patch_dir = patches_root / pkg_id
    applied_patches: list[str] = []
    if pkg_patch_dir.is_dir():
        for patch_file in sorted(pkg_patch_dir.glob("*.patch")):
            print(f"[patch] Applying {patch_file.relative_to(patches_root.parent)}", flush=True)
            run(["git", "apply", "--whitespace=nowarn", str(patch_file.resolve())], cwd=src_dir)
            applied_patches.append(patch_file.name)

    meta = {
        "defaults": defaults,
        "package": pkg,
        "applied_patches": applied_patches,
        "source_dir": str(src_dir.resolve()),
    }

    if source_bundle_dir is not None:
        tarball_name = f"{pkg_id}-{pkg['version']}-source.tar.gz"
        tarball_path = source_bundle_dir / tarball_name
        provenance = "\n".join(
            [
                f"Package:          {pkg_id}",
                f"Display Name:     {pkg['display_name']}",
                f"Upstream Repo:    {repo}",
                f"Upstream Tag:     {tag}",
                f"Verified Commit:  {actual_commit}",
                f"Version:          {pkg['version']}",
                f"License:          {pkg['license']}",
                f"Applied Patches:  {', '.join(applied_patches) if applied_patches else '(none)'}",
                f"Cargo Package:    {pkg['cargo_package']}",
                f"Cargo Features:   {', '.join(pkg.get('features', []))}",
                "",
                "This archive contains the exact corresponding source tree (with any",
                "sequoia-win patches applied) used to build the Windows binaries.",
                "",
            ]
        )
        create_source_tarball(
            src_dir=src_dir,
            tarball_path=tarball_path,
            root_name=f"{pkg_id}-{pkg['version']}",
            metadata_text=provenance,
        )
        meta["source_tarball"] = str(tarball_path.resolve())
        print(f"[source] Wrote corresponding source archive: {tarball_path}", flush=True)

    meta_path = pkg_work / "package-meta.json"
    meta_path.write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
    return meta_path


def main() -> int:
    parser = argparse.ArgumentParser(description="Prepare verified & patched upstream Sequoia sources.")
    parser.add_argument("--manifest", type=Path, default=Path("packages.toml"), help="Path to packages.toml")
    parser.add_argument("--package", help="Single package id to prepare")
    parser.add_argument("--work-dir", type=Path, default=Path("work"), help="Working checkout directory")
    parser.add_argument("--patches-dir", type=Path, default=Path("patches"), help="Patches root directory")
    parser.add_argument("--source-bundle-dir", type=Path, help="Directory to write corresponding source .tar.gz")
    parser.add_argument("--export-manifest-json", type=Path, help="Export entire manifest as JSON and exit")
    parser.add_argument("--list-ids", action="store_true", help="Print all package ids (JSON array) and exit")
    args = parser.parse_args()

    if args.list_ids:
        manifest = load_manifest(args.manifest)
        print(json.dumps([p["id"] for p in manifest.get("package", [])]))
        return 0

    if args.export_manifest_json:
        manifest = load_manifest(args.manifest)
        args.export_manifest_json.parent.mkdir(parents=True, exist_ok=True)
        args.export_manifest_json.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        return 0

    if not args.package:
        parser.error("--package is required unless --list-ids or --export-manifest-json is specified")

    prepare_package(
        manifest_path=args.manifest,
        pkg_id=args.package,
        work_dir=args.work_dir,
        patches_root=args.patches_dir,
        source_bundle_dir=args.source_bundle_dir,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
