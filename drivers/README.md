# drivers — Broadcom wireless driver packaging

Component directory for the out-of-tree Broadcom `wl` (broadcom-sta) driver used by the Mac mini Late 2014 BCM4360 (`14e4:43a0`).

```text
drivers/
├── wifi-driver-manifest.json   # machine-readable kernel/driver/firmware/userspace manifest
└── broadcom-wl/
    ├── build-wl.sh             # verify pinned inputs, build wl.ko, verify and package (Proxmox workflow)
    ├── package-deb.sh          # package wl.ko + blacklist/autoload/docs/copyright as .deb
    └── patches/                # normal-distro compatibility patches (not used by Proxmox workflow)
        ├── README.md
        └── normal-distro-kernel-7.3-strscpy.patch
```

Pinned inputs and verified build evidence:

- Headers: `proxmox-headers-7.0.14-30-pve_7.0.14-30_amd64.deb` (SHA-256 `1ef90c57…f7238`).
- Source: Debian trixie-backports `broadcom-sta-dkms_6.30.223.271-30~bpo13+1_amd64.deb` (non-free, SHA-256 `9ec80b5b…73a05`), which already carries the Debian kernel-compatibility patch series (46 patches through Linux 7.1). No repository-local patches are used by the Proxmox pinned workflow. The normal Linux distro workflow (Phase 3) will apply `patches/normal-distro-kernel-7.3-strscpy.patch` for Linux 7.3 headers; see `docs/normal-distro-feasibility.md`.
- Build: `bash drivers/broadcom-wl/build-wl.sh` in Debian 13 / WSL2 Debian; fixed `WORK=/var/tmp/pwe-wlbuild` gives bit-identical `wl.ko` and `.deb` across reruns with the same toolchain.

Detailed target facts, module/dependency/firmware paths, exact package closure for live installer and installed target, autoload/blacklist rules, licenses/redistribution constraints, T4 integration steps and live/installed verification checklists are in `docs/wifi-driver.md` and `drivers/wifi-driver-manifest.json`.

Build outputs (`wl.ko`, `*.deb`) are generated locally and ignored by Git. The Broadcom `wl` driver and its embedded firmware are proprietary (`MIXED/Proprietary`); do not commit or redistribute compiled binaries or an ISO containing them without explicit legal review (see `docs/risk-register.md` and `docs/wifi-driver.md` §8).
