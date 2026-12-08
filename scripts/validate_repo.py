#!/usr/bin/env python3
"""Offline repository validation for CI and local sanity checks.

Validates:
  - packages.toml schema, uniqueness, tag_regex, commit SHAs, and required fields
  - All patch files under patches/ are valid unified diffs with matching target package ids
  - WiX XML (packaging/wix/SequoiaPGP.wxs) is well-formed XML and covers all binaries/libs
  - Python scripts compile cleanly and unit tests pass
"""

from __future__ import annotations

import pathlib
import py_compile
import re
import sys
import tomllib
import xml.etree.ElementTree as ET

ROOT = pathlib.Path(__file__).resolve().parent.parent
REQUIRED_KEYS = {
    "id",
    "display_name",
    "description",
    "gitlab_project",
    "repo",
    "tag_regex",
    "version",
    "tag",
    "commit",
    "license",
    "cargo_package",
    "no_default_features",
    "features",
    "needs_capnp",
    "wix_feature",
    "install_subdir",
    "binaries",
}
HEX40 = re.compile(r"^[0-9a-f]{40}$")
SEMVER = re.compile(r"^\d+\.\d+\.\d+$")


def validate_manifest() -> dict:
    manifest_path = ROOT / "packages.toml"
    manifest = tomllib.loads(manifest_path.read_text(encoding="utf-8"))
    packages = manifest.get("package", [])
    if not packages:
        raise AssertionError("packages.toml defines no [[package]] entries")

    seen_ids: set[str] = set()
    for pkg in packages:
        missing = REQUIRED_KEYS - set(pkg.keys())
        if missing:
            raise AssertionError(f"Package {pkg.get('id', '?')} missing keys: {sorted(missing)}")

        pkg_id = pkg["id"]
        if pkg_id in seen_ids:
            raise AssertionError(f"Duplicate package id: {pkg_id}")
        seen_ids.add(pkg_id)

        if not SEMVER.match(pkg["version"]):
            raise AssertionError(f"{pkg_id}: invalid semver version {pkg['version']!r}")
        if not HEX40.match(pkg["commit"]):
            raise AssertionError(f"{pkg_id}: commit must be a 40-char lowercase SHA, got {pkg['commit']!r}")

        pattern = re.compile(pkg["tag_regex"])
        match = pattern.match(pkg["tag"])
        if not match or match.group("version") != pkg["version"]:
            raise AssertionError(
                f"{pkg_id}: tag {pkg['tag']!r} does not match tag_regex {pkg['tag_regex']!r} "
                f"with version {pkg['version']!r}"
            )

        if not pkg["binaries"] and not pkg.get("libraries"):
            raise AssertionError(f"{pkg_id}: must declare at least one binary or library")

    print(f"[ok] packages.toml validated ({len(packages)} packages)")
    return manifest


def validate_patches(manifest: dict) -> None:
    valid_ids = {p["id"] for p in manifest["package"]}
    patches_dir = ROOT / "patches"
    patch_count = 0
    for child in sorted(patches_dir.iterdir()):
        if not child.is_dir():
            continue
        if child.name not in valid_ids:
            raise AssertionError(f"Patch directory patches/{child.name} does not match any package id")
        for patch in sorted(child.glob("*.patch")):
            text = patch.read_text(encoding="utf-8")
            if "--- a/" not in text or "+++ b/" not in text or "@@" not in text:
                raise AssertionError(f"Patch {patch.relative_to(ROOT)} does not look like a unified git diff")
            patch_count += 1
    print(f"[ok] patches/ validated ({patch_count} patch file(s))")


def validate_wix(manifest: dict) -> None:
    wxs_path = ROOT / "packaging" / "wix" / "SequoiaPGP.wxs"
    tree = ET.parse(wxs_path)
    root = tree.getroot()
    wxs_text = wxs_path.read_text(encoding="utf-8")

    # Verify every declared binary and library dest appears in the WiX definition.
    for pkg in manifest["package"]:
        for b in pkg["binaries"]:
            if b not in wxs_text:
                raise AssertionError(f"Binary {b} from {pkg['id']} is not referenced in SequoiaPGP.wxs")
        for lib in pkg.get("libraries", []):
            if lib["dest"] not in wxs_text:
                raise AssertionError(f"Library {lib['dest']} from {pkg['id']} is not referenced in SequoiaPGP.wxs")
        if f'Id="{pkg["wix_feature"]}"' not in wxs_text:
            raise AssertionError(f"WiX Feature {pkg['wix_feature']} from {pkg['id']} not defined in SequoiaPGP.wxs")

    assert root.tag.endswith("Wix"), f"Unexpected WiX root tag: {root.tag}"
    print("[ok] packaging/wix/SequoiaPGP.wxs validated")


def validate_python_scripts() -> None:
    scripts_dir = ROOT / "scripts"
    py_files = sorted(scripts_dir.glob("*.py"))
    for f in py_files:
        py_compile.compile(str(f), doraise=True)

    # Unit-test check_upstream.py's surgical manifest updater without touching disk.
    sys.path.insert(0, str(scripts_dir))
    import check_upstream  # noqa: E402

    raw = (ROOT / "packages.toml").read_text(encoding="utf-8")
    test_upd = check_upstream.UpdateInfo(
        pkg_id="sequoia-sq",
        display_name="Sequoia sq CLI",
        old_version="1.5.1",
        new_version="1.6.0",
        old_tag="sequoia-sq/v1.5.1",
        new_tag="sequoia-sq/v1.6.0",
        old_commit="863e7aec8bbd778b644a12672cff875bcc32a728",
        new_commit="0" * 40,
        gitlab_project="sequoia-pgp/sequoia-sq",
    )
    updated = check_upstream.update_manifest_text(raw, [test_upd])
    parsed = tomllib.loads(updated)
    sq = next(p for p in parsed["package"] if p["id"] == "sequoia-sq")
    assert sq["version"] == "1.6.0"
    assert sq["tag"] == "sequoia-sq/v1.6.0"
    assert sq["commit"] == "0" * 40
    # Ensure unrelated packages were left untouched.
    sqv = next(p for p in parsed["package"] if p["id"] == "sequoia-sqv")
    assert sqv["version"] == "1.5.0"

    # Test tag selection ignores prereleases and sibling crate tags.
    fake_tags = [
        {"name": "sqz/v9.9.9", "commit": {"id": "a" * 40}},
        {"name": "sequoia-sq/v2.0.0-pqc.1", "commit": {"id": "b" * 40}},
        {"name": "sequoia-sq/v1.5.1", "commit": {"id": "c" * 40}},
        {"name": "v1.4.1", "commit": {"id": "d" * 40}},
    ]
    picked = check_upstream.select_latest_stable_tag(fake_tags, r"^(?:sequoia-sq/)?v(?P<version>\d+\.\d+\.\d+)$")
    assert picked == ("1.5.1", "sequoia-sq/v1.5.1", "c" * 40), f"Unexpected tag selection: {picked}"

    print(f"[ok] Python scripts compiled & unit checks passed ({len(py_files)} files)")


def main() -> int:
    manifest = validate_manifest()
    validate_patches(manifest)
    validate_wix(manifest)
    validate_python_scripts()
    print("[ok] All repository validations passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
