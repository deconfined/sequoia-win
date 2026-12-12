# Upstream Patches

This directory holds minimal, versioned patches applied to upstream Sequoia PGP
source trees during Windows builds (`scripts/prepare_source.py`).

## Conventions

- Place patches under `patches/<package-id>/` using zero-padded numeric prefixes
  (`0001-short-description.patch`, `0002-...`), matching standard `git format-patch`
  or `git diff` unified diff format.
- Patches are applied in lexical order after verifying the upstream tag commit SHA.
- Keep every patch as small as possible, scoped to Windows compatibility, and
  submit fixes upstream to `https://gitlab.com/sequoia-pgp/` whenever appropriate.
- When `check-upstream.yml` opens a version-bump PR and a patch no longer applies
  (either because upstream merged it or refactored the file), delete or refresh
  the patch on that PR branch.

## Current Patches

| Package | Patch | Why |
| :--- | :--- | :--- |
| `sequoia-sq` | `0001-windows-bundled-sqlite.patch` | Statically bundles SQLite (`rusqlite/bundled`) on `cfg(windows)` so `sq.exe` has no external `sqlite3.dll` runtime dependency. |
| `sequoia-sqv` | `0001-windows-output-files.patch` | Rejects verified data and verification results sent to the same Windows file, and supports `NUL` as the discard device in all upstream tests. |
| `sequoia-chameleon-gnupg` | `0001-windows-bundled-sqlite.patch` | Statically bundles SQLite (`rusqlite/bundled`) on `cfg(windows)` so `gpg-sq.exe` / `gpgv-sq.exe` have no external `sqlite3.dll` dependency. |
| `sequoia-chameleon-gnupg` | `0002-windows-compatibility.patch` | Gates Unix-only `check_fd`, `libc::ttyname(0)`, and `daemonix` under `cfg(unix)`, fixes `std::io::{stdin,stderr}` paths in `src/io.rs`, switches `libc::getpid()` to `std::process::id()`, uses `IntoRawHandle` for `pwfd` on Windows, and detaches `parcimonie` via `CREATE_NEW_PROCESS_GROUP \| DETACHED_PROCESS`. |
| `sequoia-git` | `0001-windows-crypto-cng.patch` | Upstream `v0.6.1` hardcodes `sequoia-openpgp = { version = "2" }` (defaulting to Nettle) without `[features]`; adds selectable crypto backend features (`crypto-cng`, `crypto-nettle`, `crypto-openssl`, `crypto-rust`). |
| `sequoia-octopus-librnp` | `0001-windows-vendored-openssl.patch` | Statically vendors OpenSSL (`openssl/vendored`) on `cfg(windows)` for `sequoia-net 0.30` / `hickory-client` so `rnp.dll` has no external OpenSSL DLL runtime dependency in Thunderbird. |
