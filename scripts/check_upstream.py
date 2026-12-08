#!/usr/bin/env python3
"""Check upstream Sequoia PGP GitLab repositories for newer stable releases.

Polls the GitLab REST API v4 (with retry/backoff and optional GITLAB_TOKEN),
filters tags with each package's `tag_regex`, compares semantic versions and
commit SHAs against `packages.toml`, and optionally updates `packages.toml`
in-place while preserving formatting and comments.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import time
import tomllib
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path


@dataclass
class UpdateInfo:
    pkg_id: str
    display_name: str
    old_version: str
    new_version: str
    old_tag: str
    new_tag: str
    old_commit: str
    new_commit: str
    gitlab_project: str


def parse_semver(version: str) -> tuple[int, int, int]:
    parts = version.split(".")
    if len(parts) != 3:
        raise ValueError(f"Invalid semver: {version!r}")
    return (int(parts[0]), int(parts[1]), int(parts[2]))


def fetch_gitlab_tags(project: str, token: str | None = None, per_page: int = 50) -> list[dict]:
    proj_enc = urllib.parse.quote(project, safe="")
    url = f"https://gitlab.com/api/v4/projects/{proj_enc}/repository/tags?per_page={per_page}"
    headers = {"User-Agent": "sequoia-win-updater/1.0"}
    if token:
        headers["PRIVATE-TOKEN"] = token

    for attempt in range(5):
        req = urllib.request.Request(url, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            if exc.code in (429, 500, 502, 503, 504) and attempt < 4:
                retry_after = exc.headers.get("Retry-After")
                delay = float(retry_after) if retry_after and retry_after.isdigit() else 2.0 * (2**attempt)
                print(f"[warn] HTTP {exc.code} for {project}; retrying in {delay:.1f}s...", file=sys.stderr)
                time.sleep(delay)
                continue
            raise
    raise RuntimeError(f"Failed to fetch tags for {project} after retries")


def select_latest_stable_tag(tags: list[dict], tag_regex: str) -> tuple[str, str, str] | None:
    pattern = re.compile(tag_regex)
    candidates: list[tuple[tuple[int, int, int], str, str, str]] = []
    for item in tags:
        tag_name = item.get("name", "")
        match = pattern.match(tag_name)
        if not match:
            continue
        version = match.group("version")
        commit_id = (item.get("commit") or {}).get("id")
        if not commit_id:
            continue
        candidates.append((parse_semver(version), version, tag_name, commit_id))
    if not candidates:
        return None
    candidates.sort(key=lambda row: row[0], reverse=True)
    _, best_version, best_tag, best_commit = candidates[0]
    return (best_version, best_tag, best_commit)


def update_manifest_text(raw_text: str, updates: list[UpdateInfo]) -> str:
    """Surgically update version, tag, and commit fields for changed packages."""
    update_map = {u.pkg_id: u for u in updates}
    lines = raw_text.splitlines(keepends=True)
    out: list[str] = []
    current_pkg_id: str | None = None
    in_package_header = False

    pkg_id_re = re.compile(r'^id\s*=\s*"([^"]+)"')
    field_re = re.compile(r'^(version|tag|commit)(\s*=\s*)"([^"]+)"(.*)$')

    for line in lines:
        stripped = line.strip()
        if stripped == "[[package]]":
            current_pkg_id = None
            in_package_header = True
            out.append(line)
            continue
        if stripped.startswith("[") and stripped != "[[package]]":
            in_package_header = False
            out.append(line)
            continue

        if in_package_header:
            m_id = pkg_id_re.match(stripped)
            if m_id:
                current_pkg_id = m_id.group(1)
                out.append(line)
                continue

            if current_pkg_id in update_map:
                m_field = field_re.match(line.rstrip("\r\n"))
                if m_field:
                    key, sep, _old_val, tail = m_field.groups()
                    upd = update_map[current_pkg_id]
                    new_val = {
                        "version": upd.new_version,
                        "tag": upd.new_tag,
                        "commit": upd.new_commit,
                    }[key]
                    newline = "\r\n" if line.endswith("\r\n") else ("\n" if line.endswith("\n") else "")
                    out.append(f'{key}{sep}"{new_val}"{tail}{newline}')
                    continue

        out.append(line)

    updated = "".join(out)
    # Sanity-check the resulting TOML parses cleanly and matches expected updates.
    parsed = tomllib.loads(updated)
    by_id = {p["id"]: p for p in parsed["package"]}
    for upd in updates:
        entry = by_id[upd.pkg_id]
        assert entry["version"] == upd.new_version, f"Failed updating version for {upd.pkg_id}"
        assert entry["tag"] == upd.new_tag, f"Failed updating tag for {upd.pkg_id}"
        assert entry["commit"] == upd.new_commit, f"Failed updating commit for {upd.pkg_id}"
    return updated


def format_markdown_summary(updates: list[UpdateInfo]) -> str:
    if not updates:
        return "All Sequoia PGP packages are up to date.\n"

    lines = [
        "### Upstream Sequoia PGP Release Updates",
        "",
        "| Package | Version | Tag | Commit |",
        "| :--- | :--- | :--- | :--- |",
    ]
    for u in updates:
        url = f"https://gitlab.com/{u.gitlab_project}/-/tags/{urllib.parse.quote(u.new_tag, safe='')}"
        lines.append(
            f"| `{u.pkg_id}` | `{u.old_version}` -> `{u.new_version}` | "
            f"[`{u.new_tag}`]({url}) | `{u.new_commit[:12]}` |"
        )
    lines.extend(
        [
            "",
            "Review CI build logs on `windows-latest` before merging. If any patch in `patches/`",
            "no longer applies cleanly to a new release, refresh or remove it on this branch.",
            "",
        ]
    )
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description="Check upstream Sequoia PGP releases on GitLab.")
    parser.add_argument("--manifest", type=Path, default=Path("packages.toml"), help="Path to packages.toml")
    parser.add_argument("--write", action="store_true", help="Write updates back to packages.toml")
    parser.add_argument("--package", action="append", dest="packages", help="Limit check to specific package id(s)")
    parser.add_argument("--summary-out", type=Path, help="Optional path to write Markdown update summary")
    parser.add_argument("--json-out", type=Path, help="Optional path to write JSON update metadata")
    parser.add_argument("--delay", type=float, default=0.5, help="Seconds to pause between GitLab API requests")
    args = parser.parse_args()

    raw_text = args.manifest.read_text(encoding="utf-8")
    manifest = tomllib.loads(raw_text)
    packages = manifest.get("package", [])
    if args.packages:
        wanted = set(args.packages)
        packages = [p for p in packages if p["id"] in wanted]
        missing = wanted - {p["id"] for p in packages}
        if missing:
            print(f"Unknown package id(s): {', '.join(sorted(missing))}", file=sys.stderr)
            return 2

    token = os.environ.get("GITLAB_TOKEN")
    updates: list[UpdateInfo] = []

    for idx, pkg in enumerate(packages):
        if idx > 0 and args.delay > 0:
            time.sleep(args.delay)
        pkg_id = pkg["id"]
        tags = fetch_gitlab_tags(pkg["gitlab_project"], token=token)
        latest = select_latest_stable_tag(tags, pkg["tag_regex"])
        if latest is None:
            print(f"[warn] No matching stable tag found for {pkg_id} ({pkg['gitlab_project']})", file=sys.stderr)
            continue

        new_version, new_tag, new_commit = latest
        cur_ver = parse_semver(pkg["version"])
        new_ver = parse_semver(new_version)

        if new_ver > cur_ver or (new_ver == cur_ver and (new_tag != pkg["tag"] or new_commit != pkg["commit"])):
            print(
                f"[update] {pkg_id}: {pkg['version']} ({pkg['tag']}) -> {new_version} ({new_tag}, {new_commit[:12]})"
            )
            updates.append(
                UpdateInfo(
                    pkg_id=pkg_id,
                    display_name=pkg["display_name"],
                    old_version=pkg["version"],
                    new_version=new_version,
                    old_tag=pkg["tag"],
                    new_tag=new_tag,
                    old_commit=pkg["commit"],
                    new_commit=new_commit,
                    gitlab_project=pkg["gitlab_project"],
                )
            )
        else:
            print(f"[ok] {pkg_id}: {pkg['version']} ({pkg['tag']}) is up to date")

    if args.write and updates:
        updated_text = update_manifest_text(raw_text, updates)
        args.manifest.write_text(updated_text, encoding="utf-8")
        print(f"Updated {args.manifest} with {len(updates)} package update(s).")

    summary_md = format_markdown_summary(updates)
    if args.summary_out:
        args.summary_out.parent.mkdir(parents=True, exist_ok=True)
        args.summary_out.write_text(summary_md, encoding="utf-8")

    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "has_updates": bool(updates),
            "updates": [u.__dict__ for u in updates],
        }
        args.json_out.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
