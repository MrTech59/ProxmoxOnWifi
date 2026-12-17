# iso — payload injection and ISO repackaging helpers

Working directory for low-level Proxmox VE ISO payload modifications.

## Contents

| Path | Purpose |
|---|---|
| `inject-wl-installer.sh` | Validate a built `wl.ko` against kernel `7.0.14-30-pve`, inject it plus the modprobe blacklist into an extracted `pve-installer.squashfs` tree, regenerate `depmod` metadata and fail closed if `wl.ko` does not resolve to `cfg80211.ko` or the Broadcom PCI modalias does not map to `wl`. |

Target for injection is an extracted installer squashfs tree (for example the contents of `pve-installer.squashfs` unpacked with `unsquashfs`), not the initramfs. The module tree must already exist at `usr/lib/modules/7.0.14-30-pve/`; the script fails closed if it, `cfg80211.ko`, `wl.ko`, or its expected module metadata is missing.

## Usage

```bash
bash iso/inject-wl-installer.sh <extracted-installer-root> /var/tmp/pwe-wlbuild/src/wl.ko
```

See `docs/wifi-driver.md` §7 for the complete T4 live-installer integration (userspace binaries/libraries, `wireless-regdb` files and target package pool additions) and `drivers/wifi-driver-manifest.json` for the machine-readable manifest. Hybrid BIOS+UEFI repacking and the single-ISO build entry point belong to the ISO build milestone; no prebuilt ISO or proprietary driver binary is tracked in this repository.
