#!/usr/bin/env python3
"""Generate Markdown release notes from packages.toml for GitHub Releases."""

from __future__ import annotations

import argparse
import pathlib
import tomllib
import urllib.parse


def render_release_notes(manifest: dict, release_tag: str, repo: str, patches_dir: pathlib.Path) -> str:
    lines = [
        f"## Sequoia PGP for Windows ({release_tag})",
        "",
        "Native `x86_64-pc-windows-msvc` builds compiled directly from pinned upstream "
        "GitLab release tags using the Windows Cryptography API: Next Generation (`crypto-cng`) backend.",
        "",
        "### Included Upstream Versions",
        "",
        "| Package | Version | Artifacts | Upstream Tag | Verified Commit | License | Patches |",
        "| :--- | :--- | :--- | :--- | :--- | :--- | :--- |",
    ]

    for pkg in manifest["package"]:
        pkg_id = pkg["id"]
        artifacts = list(pkg.get("binaries", [])) + [lib["dest"] for lib in pkg.get("libraries", [])]
        artifact_str = ", ".join(f"`{a}`" for a in artifacts)
        tag_url = (
            f"https://gitlab.com/{pkg['gitlab_project']}/-/tags/"
            f"{urllib.parse.quote(pkg['tag'], safe='')}"
        )
        patch_dir = patches_dir / pkg_id
        patches = sorted(p.name for p in patch_dir.glob("*.patch")) if patch_dir.is_dir() else []
        patch_str = ", ".join(f"`{p}`" for p in patches) if patches else "none"
        lines.append(
            f"| `{pkg_id}` | `{pkg['version']}` | {artifact_str} | "
            f"[`{pkg['tag']}`]({tag_url}) | `{pkg['commit'][:12]}` | "
            f"`{pkg['license']}` | {patch_str} |"
        )

    lines.extend(
        [
            "",
            "### Installation",
            "",
            "- **Installer (`.msi`)**: Installs into `C:\\Program Files\\Sequoia PGP\\`, adds `bin\\` to the system `PATH`, places `sequoia-keystore.exe` in `libexec\\sequoia\\`, and lets you choose which Sequoia components to install.",
            "- **Portable Suite (`.zip`)**: Extract anywhere and add `bin\\` to your `PATH`.",
            "- **Thunderbird (`rnp.dll`)**: See `thunderbird\\README-THUNDERBIRD.txt` inside the archive or install directory.",
            "",
            "### Verification & Supply Chain",
            "",
            "- **SHA-256 checksums**: Verify downloaded files against `SHA256SUMS.txt` using PowerShell:",
            "  ```powershell",
            "  Get-FileHash <filename> -Algorithm SHA256",
            "  ```",
            f"- **SLSA Build Provenance**: Verify GitHub Artifact Attestations with the GitHub CLI:",
            "  ```powershell",
            f"  gh attestation verify <filename> --repo {repo}",
            "  ```",
            "- **Corresponding Source (LGPL / GPL compliance)**: Exact upstream source trees with any applied Windows patches are attached as `*-source.tar.gz`.",
            "",
        ]
    )
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate GitHub Release notes from packages.toml.")
    parser.add_argument("--manifest", type=pathlib.Path, default=pathlib.Path("packages.toml"))
    parser.add_argument("--patches-dir", type=pathlib.Path, default=pathlib.Path("patches"))
    parser.add_argument("--release-tag", required=True)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--out", type=pathlib.Path, required=True)
    args = parser.parse_args()

    manifest = tomllib.loads(args.manifest.read_text(encoding="utf-8"))
    notes = render_release_notes(manifest, args.release_tag, args.repo, args.patches_dir)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(notes, encoding="utf-8")
    print(f"Wrote release notes to {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
