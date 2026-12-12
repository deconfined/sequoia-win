# sequoia-win

Native Windows (`x86_64-pc-windows-msvc`) build, patch, and packaging workflows for the [Sequoia PGP](https://sequoia-pgp.org/) tool suite using the Windows Cryptography API: Next Generation (`crypto-cng`) backend.

Instead of maintaining long-lived forks of every upstream repository, `sequoia-win` tracks pinned upstream GitLab tags and commit SHAs in [`packages.toml`](packages.toml), pulls and verifies upstream sources at build time, applies minimal patches from [`patches/`](patches/), compiles native MSVC binaries, runs smoke/crypto tests, and publishes portable `.zip` archives, a WiX v5 `.msi` installer, corresponding LGPL/GPL source archives, `SHA256SUMS.txt`, and GitHub SLSA build provenance attestations.

---

## Included Packages

| Package ID | Artifacts | Pinned Version | Upstream Repo | License |
| :--- | :--- | :--- | :--- | :--- |
| `sequoia-sq` | `sq.exe` | `1.5.1` | `sequoia-pgp/sequoia-sq` | `LGPL-2.0-or-later` |
| `sequoia-keystore-server` | `sequoia-keystore.exe` | `0.2.1` | `sequoia-pgp/sequoia-keystore` | `LGPL-2.0-or-later` |
| `sequoia-sqv` | `sqv.exe` | `1.6.0` | `sequoia-pgp/sequoia-sqv` | `LGPL-2.0-or-later` |
| `sequoia-chameleon-gnupg` | `gpg-sq.exe`, `gpgv-sq.exe` | `0.13.2` | `sequoia-pgp/sequoia-chameleon-gnupg` | `GPL-3.0-or-later` |
| `sequoia-sop` | `sqop.exe`, `sqopv.exe` | `0.38.0` | `sequoia-pgp/sequoia-sop` | `GPL-2.0-or-later` |
| `sequoia-git` | `sq-git.exe` | `0.6.1` | `sequoia-pgp/sequoia-git` | `LGPL-2.0-or-later` |
| `sequoia-wot` | `sq-wot.exe` | `0.15.4` | `sequoia-pgp/sequoia-wot` | `LGPL-2.0-or-later` |
| `sequoia-octopus-librnp` | `rnp.dll` | `1.11.1` | `sequoia-pgp/sequoia-octopus-librnp` | `LGPL-2.0-or-later` |

---

## Repository Layout

```text
sequoia-win/
├── packages.toml                         # Pinned upstream repos, tags, commit SHAs, Cargo features, smoke tests
├── patches/                              # Minimal unified diffs applied after SHA verification
│   ├── sequoia-sq/
│   ├── sequoia-sqv/
│   ├── sequoia-chameleon-gnupg/
│   └── sequoia-git/
├── scripts/
│   ├── check_upstream.py                 # Polls GitLab tags API and updates packages.toml
│   ├── prepare_source.py                 # Fetches tag, verifies commit SHA, applies patches, packs source .tar.gz
│   ├── build_package.ps1                 # Windows MSVC + CNG build, PE verification, and crypto smoke tests
│   ├── package_artifacts.ps1             # Assembles per-package .zip, suite .zip, WiX v5 .msi, SHA256SUMS.txt
│   ├── generate_release_notes.py         # Generates Markdown release notes from packages.toml
│   └── validate_repo.py                  # Offline schema, patch, WiX XML, and unit validation
├── packaging/
│   ├── wix/
│   │   ├── SequoiaPGP.wxs                # WiX v5 MSI definition (feature tree + System PATH + libexec\sequoia)
│   │   └── License.rtf                   # Upstream license summary for MSI wizard
│   └── README-THUNDERBIRD.txt            # Manual placement instructions for rnp.dll
└── .github/workflows/
    ├── ci.yml                            # PR/push matrix build (fail-fast: false) + MSI install/uninstall test
    ├── check-upstream.yml                # Daily cron checking GitLab for new stable tags -> opens PR
    └── release.yml                       # Tag push / manual release -> ZIPs + MSI + sources + SLSA attestations
```

---

## Workflows & Usage

### 1. Testing CI & Single-Package Troubleshooting
Push this repository to GitHub to run [`.github/workflows/ci.yml`](.github/workflows/ci.yml).
- Every package builds in its own parallel Windows job with `fail-fast: false`, so one package failing will never block the other 7.
- To iterate rapidly on a single package while troubleshooting, trigger **Actions -> Build and Test Windows Packages -> Run workflow** and pick a single `package` from the dropdown.

### 2. Automatic Upstream Update Checks
[`.github/workflows/check-upstream.yml`](.github/workflows/check-upstream.yml) runs daily at 08:00 UTC (or manually via `workflow_dispatch`):
- Polls the GitLab REST API v4 for each repository using its `tag_regex` (filtering out prereleases such as `-pqc.1` and unrelated monorepo crate tags such as `sqz/v*` or `softkeys/v*`).
- Opens or updates a Pull Request on `chore/update-upstream-sequoia`.
- **Optional secrets:**
  - `PR_BOT_TOKEN`: A fine-grained PAT with `contents: write` and `pull_requests: write` so auto-opened update PRs immediately trigger `ci.yml` (GitHub's default `GITHUB_TOKEN` suppresses recursive workflow triggers on PR creation).
  - `GITLAB_TOKEN`: Optional GitLab read-only token if you ever encounter unauthenticated GitLab API rate limits.

### 3. Cutting a Release
Create and push a version tag (SemVer like `v1.5.1` or CalVer like `v2026.12.7`), or run **Actions -> Release Windows Packages -> Run workflow**:
```bash
git tag v2026.12.7
git push origin v2026.12.7
```
[`.github/workflows/release.yml`](.github/workflows/release.yml) builds all 8 packages, tests installing and uninstalling the `.msi`, generates SLSA Build Provenance attestations, and attaches:
- `sequoia-pgp-<ver>-x86_64-pc-windows-msvc.msi`
- `sequoia-pgp-suite-<ver>-x86_64-pc-windows-msvc.zip`
- Per-package portable `.zip` archives (`<pkg>-<pkgver>-x86_64-pc-windows-msvc.zip`)
- Corresponding copyleft source tarballs (`<pkg>-<pkgver>-source.tar.gz`)
- `SHA256SUMS.txt`

---

## Building Locally on Windows

Prerequisites:
- Visual Studio Build Tools (Desktop development with C++)
- Rust (`rustup`, stable `x86_64-pc-windows-msvc`)
- Python 3.11+
- Git (configured with `git config --global core.autocrlf false`)
- MSYS2 or Chocolatey (for `capnp.exe` when building `sequoia-sq`, `sequoia-keystore-server`, `sequoia-chameleon-gnupg`, or `sequoia-octopus-librnp`)
- .NET SDK + WiX v5 (`dotnet tool install --global wix --version 5.0.2` and `wix extension add -g WixToolset.UI.wixext/5.0.2`) for `.msi` packaging

Build a single package:
```powershell
.\scripts\build_package.ps1 -Package sequoia-sqv
.\scripts\package_artifacts.ps1 -Package sequoia-sqv -SkipMsi
```

Build and package the entire suite (including `.msi`):
```powershell
$ids = python scripts/prepare_source.py --list-ids | ConvertFrom-Json
foreach ($id in $ids) {
    .\scripts\build_package.ps1 -Package $id
}
.\scripts\package_artifacts.ps1 -ReleaseVersion "2026.12.7"
```

---

## Troubleshooting Notes

- **Expected first-run watch items:**
  - `sequoia-chameleon-gnupg`: Upstream CI tests primarily on Linux (`daemonix` / `libc` / `sequoia-gpg-agent` / `rusqlite`). If a Windows-specific compile issue appears in a transitive dependency or `src/`, add a focused patch under `patches/sequoia-chameleon-gnupg/` and test with `workflow_dispatch` on `package: sequoia-chameleon-gnupg`.
  - `sequoia-git` / `sequoia-wot`: If `sequoia-cert-store` pulls in SQLite without `bundled` on Windows, add a `rusqlite` `bundled` patch (matching the exact semver range resolved in `Cargo.lock`) or link static SQLite via `vcpkg`.
  - `sequoia-sq` + `sequoia-keystore-server`: `sequoia-sq` is built with `PREFIX=C:\Program Files\Sequoia PGP` so the MSI layout (`libexec\sequoia\sequoia-keystore.exe`) matches `sequoia-ipc`'s daemon lookup path; if run portably without the daemon path present, `sq.exe` automatically falls back to its in-process keystore.
- **Authenticode / SmartScreen:** Unsigned Windows `.exe`/`.msi` binaries trigger Windows SmartScreen warnings. Once builds are green, consider adding Authenticode signing (e.g., via [SignPath.io](https://signpath.io/) for open-source projects or Azure Trusted Signing) as a step right before `SHA256SUMS.txt` generation in `release.yml`.
- **Adding ARM64 (`aarch64-pc-windows-msvc`) later:** Extend the runner/target matrix in `ci.yml` and `release.yml` using `windows-11-arm` runners; `build_package.ps1` and `package_artifacts.ps1` already support `aarch64-pc-windows-msvc` PE validation and WiX `-arch arm64`.
