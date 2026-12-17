# iso — payload injection and ISO repackaging helpers

Working directory for low-level Proxmox VE ISO payload modifications.

## Contents

| Path | Purpose |
|---|---|
| `inject-wl-installer.sh` | Inject a built `wl.ko`, modprobe blacklist and regenerated `depmod` metadata into an extracted `pve-installer.squashfs` tree. |

Target root for injection is an extracted installer squashfs tree (for example `.../pve-installer.squashfs` unpacked with `unsquashfs`), not the initramfs. The module tree must already exist at `usr/lib/modules/<kernel>/`; the script fails closed if it does not.

## Usage

```bash
bash iso/inject-wl-installer.sh <extracted-installer-dir> <path-to-wl.ko>
```

See `docs/wl-driver.md` for the driver build/packaging evidence and `docs/installer-integration-design.md` for how the squashfs fits into the live installer.

Hybrid BIOS+UEFI repacking and the single-ISO build entry point belong to the ISO build milestone; no prebuilt ISO or proprietary driver binary is tracked in this repository.
