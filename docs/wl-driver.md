# Broadcom `wl` driver packaging for Proxmox Wi-Fi Edition (T3)

Status: **built and statically verified** — `wl.ko` compiles for the exact
kernel shipped in the PVE 9.3-1 ISO (`7.0.14-30-pve`) and is packaged as a
`.deb`. No hardware module-load evidence yet (requires the Mac mini).

## 1. Target facts (verified against the ISO)

| Item | Value | Evidence |
|------|-------|----------|
| ISO | proxmox-ve_9.3-1.iso, SHA256 `cc4fc97b…bd36` | T2 |
| Kernel | `7.0.14-30-pve` (`proxmox-kernel-7.0.14-30-pve-signed_7.0.14-30_amd64.deb`) | `/proxmox/packages/` |
| Kernel headers | `proxmox-headers-7.0.14-30-pve_7.0.14-30_amd64.deb`, SHA256 `1ef90c57…f7238`, self-contained (no Depends) | pve-no-subscription repo |
| Module signing | `CONFIG_MODULE_SIG=y`, **`CONFIG_MODULE_SIG_FORCE` unset** → unsigned modules load (tainted) | `boot/config-7.0.14-30-pve` |
| Wireless stack in kernel | `CFG80211=m`, `MAC80211=m`, `BRCMFMAC=m`(+PCIE), `B43=m`, `BCMA=m`, `SSB=m` — all shipped as `.ko` | kernel deb contents |
| wl dependencies | `depends: cfg80211` only (no mac80211/libarc4 needed — wl is fullmac) | `modinfo wl.ko`, `modinfo cfg80211.ko` |
| PCI matching | wl binds **any** Broadcom PCI network-class device (`pci:v*d*sv*sd*bc02sc80i*`); chip check is internal via `wlc_chipmatch` | `wl_id_table`, `wl_pci_probe` |

## 2. Driver package selection

**Chosen: `broadcom-sta` 6.30.223.271 (the `wl` driver), built out-of-tree.**

- Debian trixie `non-free` ships `broadcom-sta-dkms 6.30.223.271-26`
  (Depends: `dkms >= 2.1.0.0`). Same upstream version as Ubuntu noble.
- Alternatives considered:
  - **DKMS on the installed target** — rejected as primary: would require
    shipping `proxmox-headers-7.0.14-30-pve` + `dkms` + a C toolchain
    (gcc/make/libc-dev, ~100+ MB) into the ISO, and DKMS build would run
    unattended at install time. Fragile. Kept as documented fallback.
  - **brcmfmac (in-kernel)** — firmware `brcmfmac43602-pcie.bin` already
    ships in `pve-firmware` and installer squashfs. Historically unreliable
    for BCM4360 on Macs (board/NVRAM quirks). Kept as fallback; wl is the
    proven path on this exact hardware.
- Firmware: **none required externally.** The wl driver embeds firmware
  for PCIe chips like BCM4360 (verified: `wl.ko` contains no
  `request_firmware`/`.hcd` references). NVRAM parameters come from the
  device (Mac EFI/OTP). Debian's `broadcom-sta-dkms` likewise ships no
  `.hcd` files.

## 3. Kernel 6.17+ porting patches (required)

Upstream broadcom-sta 6.30.223.271 does **not** compile on kernel ≥ 6.17.
Changes landed in 6.17 (timer API rename + cfg80211 `radio_idx`) plus
kbuild dropping `EXTRA_CFLAGS`/`EXTRA_LDFLAGS`. Three patches applied
(see `drivers/broadcom-wl/patches/`):

1. `0001` — Makefile: `EXTRA_CFLAGS`→`ccflags-y`, link prebuilt
   `lib/wlc_hybrid.o_amd64` via `wl-objs` (renamed `wlc_hybrid_shipped.o`),
   `OBJECT_FILES_NON_STANDARD_*` objtool exemptions.
2. `0002` — `wl_linux.c`: `from_timer`→`timer_container_of`,
   `del_timer`→`timer_delete` (gated `>= KERNEL_VERSION(6,17,0)`).
3. `0003` — `wl_cfg80211_hybrid.c`: `radio_idx` parameter added to
   `set_wiphy_params`, `set_tx_power`, `get_tx_power` (gated `>= 6.17`).

Build also requires `make delay-objtool=` because the final `wl.o` link
runs objtool (kernel has `CONFIG_X86_KERNEL_IBT`) and the prebuilt
`wlc_hybrid` blob has no annotations. BTF skipped (no vmlinux) — optional
for module loading.

Credit: patch approach mirrors community fixes
(`rgardam/mbp2013-ubuntu-broadcom`, BCM4360 MacBook Pro 2013).

## 4. Build result (evidence)

```
vermagic: 7.0.14-30-pve SMP preempt mod_unload modversions
depends:  cfg80211
name:     wl
size:     9,993,080 bytes
```

- Built against official `proxmox-headers-7.0.14-30-pve` → modversions
  CRCs match the signed kernel's `Module.symvers`.
- `MODULE_SIG_FORCE` unset → unsigned module loads (kernel taints).
- Package: `pve-broadcom-sta-wl_6.30.223.271-1_amd64.deb`
  SHA256 `4ed6db298925db06c86315c72b1f38a08f1d392db2be1dde4a3bfee136011c89`
  (built artifact in WSL `~/pkg/`; regenerate via `package-deb.sh`).

## 5. Where the module must live

| Location | Needed? | Why |
|----------|---------|-----|
| Installer environment (`pve-installer.squashfs` → `/usr/lib/modules/7.0.14-30-pve/`) | **Yes** | `switch_root` into overlay of installer+base squashfs; full module tree incl. cfg80211/brcmfmac/b43 already present — only `wl.ko` missing. Wi-Fi config during install happens here. |
| Installer initramfs (`initrd.img` `/lib/modules`) | **No** | initramfs only finds/mounts ISO and switch_roots; no ipconfig/wifi use pre-switch_root. |
| Installed system (`/lib/modules/…` via `.deb` in `/proxmox/packages`) | **Yes** | Persistent Wi-Fi after install; `.deb` is dpkg-installed with all pool packages. |

### Installed-system packaging

Drop `pve-broadcom-sta-wl_6.30.223.271-1_amd64.deb` into the ISO's
`/proxmox/packages/` pool. The installer dpkg-installs everything there.
The deb provides:

- `wl.ko` at `/lib/modules/7.0.14-30-pve/updates/dkms/wl.ko`
- `/etc/modprobe.d/pve-broadcom-sta-wl.conf` — blacklists `b43`,
  `b43legacy`, `b44`, `bcma`, `brcm80211`, `brcmsmac`, `brcmfmac`, `ssb`
  (so wl wins the PCI device)
- `/etc/modules-load.d/pve-broadcom-sta-wl.conf` — loads `wl` at boot
- `postinst`/`postrm` run `depmod -a 7.0.14-30-pve`
- `Depends: proxmox-kernel-7.0 (= 7.0.14-30)` — pins to ISO kernel;
  **rebuild required on kernel updates** (documented limitation)

### Installer-environment injection

`iso/inject-wl-installer.sh <installer-sqfs> <wl.ko>`:

1. copies `wl.ko` → `usr/lib/modules/7.0.14-30-pve/updates/dkms/wl.ko`
2. writes `/usr/lib/modprobe.d/pve-broadcom-sta-wl.conf` blacklists
3. ensures `lib -> usr/lib` symlink (normally supplied by pve-base)
4. runs `depmod -b <sqfs> 7.0.14-30-pve` — verified: produces
   `updates/dkms/wl.ko: kernel/net/wireless/cfg80211.ko` in modules.dep

Validated on a hardlinked copy of the extracted installer tree
(original `modules.dep*`/`modules.alias*` checksums unchanged —
depmod writes via rename).

## 6. Open items / risks

- **No module-load evidence yet.** `vermagic`+modversions match is
  necessary but not sufficient; first real test is `modprobe wl` /
  `ip link` on the Mac mini (expect `wlx<mac>` interface per
  `BRCM_WLAN_IFNAME=wlan%d`… actually wl names interfaces `wlx*` by
  default; previous session saw `wlan0` — naming depends on udev/ifrename,
  flag for the installer/persistence components).
- Kernel updates on the installed host will orphan `wl.ko`; the build
  script makes rebuilds reproducible but it is manual.
- `wl` is proprietary (Broadcom); redistribution terms should be
  reviewed before publishing binaries. Source patches are fine;
  consider shipping build script + patches and letting users build, or
  document the licensing position.
- brcmfmac remains a fallback if wl misbehaves on this unit.
