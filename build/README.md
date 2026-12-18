# build — toolchain bootstrap and ISO build pipeline

This directory owns host-side build tooling for Proxmox Wi-Fi Edition.

## Contents

| Path | Purpose |
|---|---|
| `bootstrap-build-env.sh` | Install the pinned ISO build toolchain for the detected distribution. Idempotent; requires root for real installs. |
| `check-build-env.sh` | Read-only validation of commands, boot assets and pinned package versions. Exits non-zero on any failure. |
| `build-wifi-iso.sh` | T8 single hybrid BIOS+UEFI ISO build entry point: pinned-input/toolchain validation, official ISO extraction, T4-T7 payload/injection, deterministic squashfs/ISO repack, output validation, build manifest and SHA256SUMS. |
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

The ISO acquisition, verification, extraction-analysis and single hybrid BIOS+UEFI build entry point live in this directory. The authoritative build/verification/reproducibility documentation is `docs/iso-build.md`.

## Wi-Fi payload build (T4)

The manifest-driven live/target payload stages live in `iso/` and consume
`drivers/wifi-driver-manifest.json`; see `docs/wifi-payload-integration.md`
for every added file and the full verification commands. Minimal flow:

```bash
# after bootstrap/check-build-env.sh and extracting the official pool
bash iso/build-wifi-payload.sh --iso-tree <extracted-official-iso-tree>
sudo bash iso/inject-wifi-live.sh <extracted-pve-installer-root> /var/tmp/pwe-wifi-payload/payload
bash iso/inject-wifi-target-pool.sh <extracted-official-iso-tree> /var/tmp/pwe-wifi-payload/payload
bash iso/verify-wifi-payload.sh --payload /var/tmp/pwe-wifi-payload/payload \
    --installer-root <extracted-pve-installer-root> --target-root <target-root> \
    --initrd-root <extracted-initrd-root> --iso-tree <extracted-official-iso-tree>
```

## Single hybrid ISO build (T8)

Run from a clean checkout as root with a verified official ISO and a native-Linux work directory:

```bash
sudo bash build/build-wifi-iso.sh \
    --iso /path/to/proxmox-ve_9.3-1.iso \
    --work /var/tmp/pwe-t8-build/work \
    --out /var/tmp/pwe-t8-build/out
```

Outputs in `--out`: `proxmox-ve_9.3-1-pwe1-amd64.iso`, `proxmox-ve_9.3-1-pwe1-amd64.iso.manifest.json`, `SHA256SUMS`. The script rebuilds the pinned T4 payload from current sources, injects T4-T7 live/target changes, repacks `pve-installer.squashfs` deterministically (`zstd -19`, 1 MiB blocks, xattrs, sorted traversal, fixed timestamps), repacks one hybrid ISO, validates 111 boot/metadata/pool checks (including all 561 `/proxmox/packages` entries and 327 `/dists/trixie` entries in the output ISO) plus 86 payload checks, full squashfs content verification and official/updated-tree pool+dists integrity verification, and publishes outputs atomically. `--work` must be a native Linux filesystem (not WSL `/mnt/g` drvfs); workspace/output directories must be gitignored when inside the repo. See `docs/iso-build.md` for prerequisites, pinned inputs, manifest schema, reproducibility controls and evidence. `--allow-dirty` is for development builds only; clean checkout is required by default.
