# build — toolchain bootstrap and ISO build pipeline

This directory owns host-side build tooling for Proxmox Wi-Fi Edition.

## Contents (baseline)

| Path | Purpose |
|---|---|
| `bootstrap-build-env.sh` | Install the pinned ISO build toolchain for the detected distribution. Idempotent; requires root for real installs. |
| `check-build-env.sh` | Read-only validation of commands, boot assets and pinned package versions. Exits non-zero on any failure. |
| `versions/debian-13.5.tsv` | Pinned package/version lock verified on Debian 13.5 (trixie), the Proxmox VE 9.3 base. |
| `versions/ubuntu-24.04.tsv` | Pinned package/version lock for Linux Mint 22.x / Ubuntu 24.04 (noble); not yet executed on the Mint desktop. |

## Verified commands

Run inside the Linux build environment (or from Windows via `wsl.exe -d Debian -u root -- bash ...`):

```bash
sudo ./build/bootstrap-build-env.sh
./build/check-build-env.sh
./tests/run-component-tests.sh
```

`bootstrap-build-env.sh --dry-run` prints the apt action without changing the system. `--allow-drift` installs missing packages by name when a pinned version has left the archive; `check-build-env.sh --allow-drift` accepts existing version drift.

## Version locking

`versions/*.tsv` is the source of truth for the verified toolchain. Each line is `package<TAB>version`; the bootstrap installs `package=version` so a clean machine reproduces the same tools. Update a lock only after running bootstrap and `check-build-env.sh` on a clean environment of that distribution.

The ISO acquisition, verification, extraction-analysis and single-ISO build entry points for the pipeline milestones belong in this directory; the T1 baseline intentionally contains only environment tooling.
