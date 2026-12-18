# Official Proxmox VE ISO Architecture — ISO Investigation (Milestone 2 / T2)

**Investigated:** 2026-12-17 (WSL2 Debian 13.5, repository at `/mnt/g/Dev/ProxmoxWifiEdition`)
**Official ISO:** `proxmox-ve_9.3-1.iso` — Proxmox Virtual Environment 9.3, ISO release 1 (2026-11-25)
**ISO SHA-256:** `cc4fc97b9ac3a5712ad5b665195753571923a18e11f5c2ebb113fdc29a50bd36`
**Source:** <https://download.proxmox.com/iso/proxmox-ve_9.3-1.iso>
**Status:** downloaded, SHA-256 and OpenPGP verified, extracted read-only outside the repository, and inspected. **No ISO file or installer payload was modified in this task.**

This document records the verification transcript, the exact extracted-tree findings with paths, and the safe extension points/constraints for adding Broadcom `wl` support, a Wi-Fi installer stage and persistent target networking in later milestones.

---

## 1. Official ISO acquisition and verification

### 1.1 Selected release and official sources

The Proxmox download index at <https://download.proxmox.com/iso/> lists `proxmox-ve_9.3-1.iso` as the current amd64 Proxmox VE ISO (1.7G, dated 2026-11-25). `Release.txt` on the ISO confirms Proxmox Virtual Environment 9.3 (25.11.2026) based on Debian 13.8 Trixie, with kernel 7.0 (ZFS 2.4.4), QEMU 11.1 and LXC 7.0.

| Item | Value |
|---|---|
| ISO filename | `proxmox-ve_9.3-1.iso` |
| ISO URL | `https://download.proxmox.com/iso/proxmox-ve_9.3-1.iso` |
| Checksum URL | `https://download.proxmox.com/iso/proxmox-ve_9.3-1.iso.sha256` |
| Signature URL | `https://download.proxmox.com/iso/proxmox-ve_9.3-1.iso.asc` |
| SHA256SUMS URL | `https://download.proxmox.com/iso/SHA256SUMS` |
| Release key (Trixie) | `https://enterprise.proxmox.com/debian/proxmox-release-trixie.gpg` |
| Release key (Bookworm, second signature on `.asc`) | `https://enterprise.proxmox.com/debian/proxmox-release-bookworm.gpg` |
| Size | 1,808,074,752 bytes (1,724 MiB) |
| SHA-256 | `cc4fc97b9ac3a5712ad5b665195753571923a18e11f5c2ebb113fdc29a50bd36` |
| Trixie key fingerprint | `24B3 0F06 ECC1 836A 4E5E  FECB A7BC D142 0BFE 778E` (`24B30F06ECC1836A4E5EFECBA7BCD1420BFE778E`) |
| Bookworm key fingerprint | `F4E1 36C6 7CDC E41A E6DE  6FC8 1140 AF8F 639E 0C39` (`F4E136C67CDCE41AE6DE6FC81140AF8F639E0C39`) |

The `.asc` file carries two detached OpenPGP signatures: one from the Proxmox Trixie Release Key and one from the Proxmox Bookworm Release Key. Both release-key fingerprints match the values published by Proxmox on the download page. The key-trust warnings in the transcript below are expected: the keys were fetched directly from Proxmox and checked by fingerprint, not through a Web of Trust.

### 1.2 Reproducible download and verification commands

Run in WSL2 Debian 13 with an ignored scratch directory outside the repository (for example `~/pwe-build/t2-iso/download`):

```bash
mkdir -p ~/pwe-build/t2-iso/download
cd ~/pwe-build/t2-iso/download

curl -fL --retry 3 -o proxmox-ve_9.3-1.iso https://download.proxmox.com/iso/proxmox-ve_9.3-1.iso
curl -fsSL -o proxmox-ve_9.3-1.iso.sha256 https://download.proxmox.com/iso/proxmox-ve_9.3-1.iso.sha256
curl -fsSL -o proxmox-ve_9.3-1.iso.asc    https://download.proxmox.com/iso/proxmox-ve_9.3-1.iso.asc
curl -fsSL -o proxmox-release-trixie.gpg  https://enterprise.proxmox.com/debian/proxmox-release-trixie.gpg
curl -fsSL -o proxmox-release-bookworm.gpg https://enterprise.proxmox.com/debian/proxmox-release-bookworm.gpg

chmod 444 proxmox-ve_9.3-1.iso

# 1) Checksum against the official per-file checksum and the aggregate list
sha256sum -c proxmox-ve_9.3-1.iso.sha256
curl -fsSL https://download.proxmox.com/iso/SHA256SUMS | grep ' proxmox-ve_9.3-1.iso$'

# 2) Confirm the release-key fingerprints, then verify the detached signature
gpg --show-keys --with-fingerprint proxmox-release-trixie.gpg
gpg --show-keys --with-fingerprint proxmox-release-bookworm.gpg
GNUPGHOME=$(mktemp -d) gpg --batch --no-default-keyring \
  --keyring "$PWD/proxmox-release-trixie.gpg" \
  --keyring "$PWD/proxmox-release-bookworm.gpg" \
  --verify proxmox-ve_9.3-1.iso.asc proxmox-ve_9.3-1.iso
```

Checksum verification is mandatory. During this session a first transfer produced a full-size file that failed `sha256sum -c`; it was discarded and re-downloaded. The transcript below is from the verified re-download; both independent copies (`~/pwe-build/t2-iso/download/proxmox-ve_9.3-1.iso` and the scratch backup `/mnt/g/pwe-t2/proxmox-ve_9.3-1.iso`) remained at SHA-256 `cc4fc97b…50bd36` before and after extraction.

### 1.3 Verification transcript (verbatim output)

```text
== Date (UTC) ==
2026-12-17T20:37:36Z
== Official source URLs ==
ISO:        https://download.proxmox.com/iso/proxmox-ve_9.3-1.iso
Checksum:   https://download.proxmox.com/iso/proxmox-ve_9.3-1.iso.sha256
Signature:  https://download.proxmox.com/iso/proxmox-ve_9.3-1.iso.asc
SHA256SUMS: https://download.proxmox.com/iso/SHA256SUMS
Trixie key: https://enterprise.proxmox.com/debian/proxmox-release-trixie.gpg
Bookworm key: https://enterprise.proxmox.com/debian/proxmox-release-bookworm.gpg
== Downloaded file ==
proxmox-ve_9.3-1.iso  size=1808074752 bytes  mode=-r--r--r--
proxmox-ve_9.3-1.iso: ISO 9660 CD-ROM filesystem data (DOS/MBR boot sector) 'PVE' (bootable)
== Official .sha256 ==
cc4fc97b9ac3a5712ad5b665195753571923a18e11f5c2ebb113fdc29a50bd36  proxmox-ve_9.3-1.iso
== SHA256SUMS entry ==
cc4fc97b9ac3a5712ad5b665195753571923a18e11f5c2ebb113fdc29a50bd36  proxmox-ve_9.3-1.iso
== sha256sum -c ==
proxmox-ve_9.3-1.iso: OK
== Release key fingerprints ==
pub   rsa4096 2024-11-10 [SCEA] [expires: 2034-11-10]
      24B3 0F06 ECC1 836A 4E5E  FECB A7BC D142 0BFE 778E
uid                      Proxmox Trixie Release Key <proxmox-release@proxmox.com>

pub   rsa4096 2022-11-27 [SC] [expires: 2032-11-24]
      F4E1 36C6 7CDC E41A E6DE  6FC8 1140 AF8F 639E 0C39
uid                      Proxmox Bookworm Release Key <proxmox-release@proxmox.com>

== Detached OpenPGP signature verification ==
gpg: Signature made Wed 25 Nov 2026 01:28:59 PM GMT
gpg:                using RSA key 24B30F06ECC1836A4E5EFECBA7BCD1420BFE778E
gpg: Good signature from "Proxmox Trixie Release Key <proxmox-release@proxmox.com>" [unknown]
gpg: WARNING: This key is not certified with a trusted signature!
gpg:          There is no indication that the signature belongs to the owner.
Primary key fingerprint: 24B3 0F06 ECC1 836A 4E5E  FECB A7BC D142 0BFE 778E
gpg: Signature made Wed 25 Nov 2026 01:29:05 PM GMT
gpg:                using RSA key F4E136C67CDCE41AE6DE6FC81140AF8F639E0C39
gpg: Good signature from "Proxmox Bookworm Release Key <proxmox-release@proxmox.com>" [unknown]
gpg: WARNING: This key is not certified with a trusted signature!
gpg:          There is no indication that the signature belongs to the owner.
Primary key fingerprint: F4E1 36C6 7CDC E41A E6DE  6FC8 1140 AF8F 639E 0C39
verification exit status: 0
```

### 1.4 Extraction commands used

```bash
ISO=~/pwe-build/t2-iso/download/proxmox-ve_9.3-1.iso
WORK=~/pwe-build/t2-iso

# Full ISO9660/Rock Ridge tree (read-only analysis; scratch outside repo)
xorriso -osirrox on -indev "$ISO" -extract / "$WORK/iso-tree"

# SquashFS payloads
unsquashfs -no-progress -d "$WORK/installer-sqfs" "$WORK/iso-tree/pve-installer.squashfs"
unsquashfs -no-progress -d "$WORK/base-sqfs"      "$WORK/iso-tree/pve-base.squashfs"

# Initramfs: single Zstandard-compressed cpio archive
mkdir -p "$WORK/initrd"
(cd "$WORK/initrd" && zstd -dc "$WORK/iso-tree/boot/initrd.img" | \
  cpio -idm --no-absolute-filenames)

# Structural metadata
xorriso -indev "$ISO" -pvd_info
xorriso -indev "$ISO" -report_el_torito plain
xorriso -indev "$ISO" -report_system_area plain
xorriso -indev "$ISO" -report_el_torito as_mkisofs
unsquashfs -s "$WORK/iso-tree/pve-installer.squashfs"
unsquashfs -s "$WORK/iso-tree/pve-base.squashfs"
```

Extracted-tree integrity was checked against the ISO itself: all 554 `.deb` files in `proxmox/packages/` matched the SHA-256 values in `proxmox/packages/Packages` (`stanzas=554 ok=554 bad=0 missing=0`), key files were re-read directly from the squashfs/ISO and matched, and the ISO SHA-256 was unchanged after extraction.

---

## 2. ISO image layout and boot chain

### 2.1 Volume and hybrid boot metadata

| Property | Value |
|---|---|
| Filesystem | ISO 9660 + Rock Ridge v1, no Joliet |
| Volume ID | `PVE` |
| Volume UUID (`blkid`) | `2026-11-25-12-34-37-00` (matches `.disk/2026-11-25-12-34-37-00.uuid`) |
| PVD creation/modification time | `2026112512343700` (2026-11-25 12:34:37 UTC) |
| Size | 882,849 × 2048-byte blocks (1,808,074,752 bytes) |
| Data preparer | `XORRISO-1.5.6 2023.06.07.180001, LIBISOBURN-1.5.6, LIBISOFS-1.5.6, LIBURN-1.5.6` |
| Hybrid layout | MBR protective-msdos-label + `grub2-mbr` + GPT + APM + HFS+ (`-hfsplus`, `cyl-align-off`) |
| GPT partitions | 1 `Gap0` (LBA 64, 572 sectors); 2 EFI System `EFI boot partition` (LBA 636, 16,384 sectors, `/efi.img`); 3 `HFSPLUS` (LBA 17,020, 3,513,728 sectors); 4 `Gap1` (LBA 3,530,748, 600 sectors) |
| Apple HFS+ hybrid | APM `HFSPLUS_Hybrid`; `/System/Library/CoreServices/{boot.efi,.disk_label,SystemVersion.plist}` and empty `/mach_kernel` stub present |
| Other root entries | `debian -> .` symlink; `.cd-info`; `.disk/info`; `.pve-cd-id.txt`; `auto-installer-capable` (empty marker); `Release.txt`; `COPYING`; `COPYRIGHT`; `EULA` |

El Torito boot catalog is `/boot/boot.cat` at LBA 4677. Entries reported by `xorriso -report_el_torito plain`:

| Entry | Platform | Load size (sectors) | LBA | Image path | Options |
|---|---|---|---|---|---|
| 1 | BIOS | 4 | 6042 | `/boot/grub/i386-pc/eltorito.img` (31,321 bytes) | `boot-info-table`, `grub2-boot-info` |
| 2 | UEFI | 16384 | 159 | `/efi.img` (8,388,608 bytes, FAT12 ESP image) | `-no-emul-boot` |

`xorriso -report_el_torito as_mkisofs` output — the exact option set needed to preserve the hybrid/BIOS/UEFI layout when repacking:

```text
-V 'PVE'
--modification-date='2026112512343700'
--grub2-mbr --interval:local_fs:0s-15s:zero_mbrpt,zero_gpt,zero_apm:'<ISO file>'
--protective-msdos-label
-partition_cyl_align off
-partition_offset 0
-partition_hd_cyl 108
-partition_sec_hd 32
-apm-block-size 2048
-hfsplus
-efi-boot-part --efi-boot-image
-c '/boot/boot.cat'
-b '/boot/grub/i386-pc/eltorito.img'
-no-emul-boot
-boot-load-size 4
-boot-info-table
--grub2-boot-info
-eltorito-alt-boot
-e '/efi.img'
-no-emul-boot
-boot-load-size 16384
```

### 2.2 BIOS boot path

- El Torito entry 1 boots `/boot/grub/i386-pc/eltorito.img` (GRUB2 BIOS core + module tree in `/boot/grub/i386-pc/`).
- GRUB reads the shared menu configuration `/boot/grub/grub.cfg` (6,487 bytes). Fonts/theme are `/boot/grub/{fonts/unicode.pf2,pvetheme/}`; serial console is appended when `serial --unit=0 --speed=115200` succeeds.
- All installer entries load the same kernel and initramfs:
  - kernel: `/boot/linux26`
  - initramfs: `/boot/initrd.img`
  - common arguments: `ro ramdisk_size=16777216 rw quiet splash=silent`
- Menu entries and distinguishing kernel arguments:

| Menu entry | Kernel arguments (beyond `ro ramdisk_size=16777216 rw`) |
|---|---|
| Install Proxmox VE (Graphical) | `quiet splash=silent` |
| Install Proxmox VE (Terminal UI) | `quiet splash=silent proxtui` |
| Install Proxmox VE (Terminal UI, Serial Console) | `splash=verbose proxtui console=ttyS0,115200` |
| Install Proxmox VE (Automated) | `quiet splash=silent proxmox-start-auto-installer` (top-level menu with 10 s timeout only if `/auto-installer-mode.toml` exists; otherwise under Advanced Options) |
| Graphical / Terminal UI, nomodeset | graphical/TUI arguments plus `nomodeset` |
| Graphical / Terminal UI Debug Mode | `splash=verbose proxdebug` (plus `proxtui` for TUI) |
| Serial Console Debug Mode | `splash=verbose proxdebug proxtui console=ttyS0,115200` |
| Rescue Boot | boots `(lvm/pve-root)/boot/pve/vmlinuz` with `root=/dev/mapper/pve-root`, or ZFS `root=ZFS=rpool/ROOT/pve-1 boot=zfs` |
| Test memory (memtest86+) | `/boot/memtest86+x86_64` |
| UEFI Firmware Settings | `fwsetup` (UEFI only, unless lockdown) |

`/boot/grub/grub.cfg` is the single menu file shared by the BIOS and UEFI boot paths.

### 2.3 UEFI boot path and Secure Boot chain

- The EFI System Partition is the 8 MiB FAT12 image `/efi.img` (GPT partition 2, LBA 636). It contains:
  - `EFI/BOOT/BOOTX64.EFI` — 1,032,032 bytes, SHA-256 `9dee7152ef3b7acbe621fcff45ed96b589282ab2ff623dd4ebc776ff605fcb37`. Strings identify it as UEFI SHIM (`UEFI SHIM`, vendor `grub.proxmox`). `sbverify --list` shows two signatures: Microsoft UEFI CA 2011 (`Microsoft Windows UEFI Driver Publisher`) and Microsoft UEFI CA 2023.
  - `EFI/BOOT/grubx64.efi` — 2,329,192 bytes, SHA-256 `598fb16488fdab6902da29b33a755f6fbad23ac0d0eafa82224be345782401ae`. Signed by `Proxmox Server Solutions GmbH / Secure Boot Sign 2023` (issuer `Proxmox Server Solutions GmbH / Secure Boot CA`).
  - `EFI/BOOT/grub.cfg` — 296 bytes:
    ```text
    search --fs-uuid --set=root 2026-11-25-12-34-37-00
    set prefix=(${root})/boot/grub
    source ${prefix}/grub.cfg
    insmod part_acorn
    ...
    insmod part_gpt
    insmod part_msdos
    ...
    ```
- The same files also exist on the ISO9660 tree as `/efi/boot/bootx64.efi`, `/efi/boot/grubx64.efi`, `/efi/boot/grub.cfg`, plus `/boot/grubx64.efi.signed` (2,685,544 bytes, SHA-256 `6e2816d2f2e27b66ef1a6d9af23aab14877c28ce923d1884f56a750d82ddf213`), which is also signed by the Proxmox Secure Boot CA.
- Consequence for repacking: the UEFI path depends on the filesystem UUID `2026-11-25-12-34-37-00` being searchable and on `grub.cfg` being reachable at `/boot/grub/grub.cfg`. If a rebuild changes the ISO modification date/UUID, **both** `/efi/boot/grub.cfg` (and its copy inside `efi.img` at `EFI/BOOT/grub.cfg`) and the `.disk/<uuid>.uuid` filename must be updated consistently. The shim and GRUB binaries should not be replaced: they carry the Secure Boot signatures.

### 2.4 ISO root inventory (outside the package pools)

| ISO path | Size / type | Role |
|---|---|---|
| `/boot/linux26` | 16,350,312 bytes | Installer kernel bzImage |
| `/boot/initrd.img` | 55,393,622 bytes | Installer initramfs (Zstandard cpio) |
| `/boot/grub/grub.cfg` | 6,487 bytes | Shared BIOS/UEFI menu |
| `/boot/grub/i386-pc/eltorito.img` | 31,321 bytes | BIOS El Torito boot image |
| `/boot/grubx64.efi.signed` | 2,685,544 bytes | Proxmox Secure Boot CA-signed GRUB |
| `/boot/memtest86+x86_64` | 207,776 bytes | memtest86+ |
| `/efi.img` | 8,388,608 bytes | FAT12 ESP image (UEFI El Torito entry) |
| `/efi/boot/{bootx64.efi,grubx64.efi,grub.cfg}` | 1,032,032 / 2,329,192 / 296 bytes | ESP contents duplicated on ISO9660 |
| `/pve-installer.squashfs` | 686,108,672 bytes | Live installer environment payload |
| `/pve-base.squashfs` | 114,626,560 bytes | Base filesystem template for the installed target |
| `/proxmox/packages/` | 554 `.deb` + `Packages` | Target package pool installed by the installer |
| `/proxmox/pve-base.cnt` | 12,363 | File count used for base-extraction progress |
| `/dists/trixie/` | 327 `.deb` entries + `Release`, `Packages`, `Packages.gz` | On-ISO APT repository (not used by the installer) |
| `/.cd-info`, `.disk/info` | product metadata | `RELEASE='9.3'`, `ISORELEASE='1'`, `ISONAME='proxmox-ve'`, `ARCH='amd64'`, `PRODUCT='pve'` |
| `/.pve-cd-id.txt` | 37 bytes | ISO identifier `01a212ae-abac-7db3-9d92-09149ac34b46` checked by the initrd |
| `/.disk/2026-11-25-12-34-37-00.uuid` | empty marker | Matches UEFI `search --fs-uuid` value |
| `/auto-installer-capable` | empty file | Automation capability marker |
| `/System/Library/CoreServices/*`, `/mach_kernel` | Apple/HFS+ metadata | Apple hybrid boot compatibility; `mach_kernel` is empty |

---

## 3. Kernel and initramfs

### 3.1 Kernel

| Fact | Value |
|---|---|
| ISO path | `/boot/linux26` (16,350,312 bytes) |
| SHA-256 | `9dc3d3cac056a14818ae8f55e33f1c28caeaef24e4e2823074398a6dfcf7e5c9` |
| Format/version | x86 bzImage: `7.0.14-30-pve (build@proxmox) #1 SMP PREEMPT_DYNAMIC PMX 7.0.14-30 (2026-11-16T21:55Z)` |
| Identical copy in installer squashfs | `/boot/vmlinuz-7.0.14-30-pve` (same SHA-256) |
| Matching symbols/config in installer squashfs | `/boot/System.map-7.0.14-30-pve` (10,396,332 bytes), `/boot/config-7.0.14-30-pve` (308,500 bytes) |
| Target kernel package | `/proxmox/packages/proxmox-kernel-7.0.14-30-pve-signed_7.0.14-30_amd64.deb` (131,388,768 bytes) |

Kernel configuration lines relevant to Wi-Fi, modules and Secure Boot (from `installer-sqfs/boot/config-7.0.14-30-pve`):

```text
CONFIG_CFG80211=m
CONFIG_CFG80211_WEXT=y
CONFIG_CFG80211_REQUIRE_SIGNED_REGDB=y
CONFIG_CFG80211_USE_KERNEL_REGDB_KEYS=y
CONFIG_MAC80211=m
CONFIG_RFKILL=y
CONFIG_RFKILL_INPUT=y
CONFIG_WLAN=y
CONFIG_WIRELESS=y
CONFIG_WLAN_VENDOR_BROADCOM=y
CONFIG_BRCMFMAC=m
CONFIG_BRCMUTIL=m
CONFIG_B43=m
CONFIG_B43LEGACY=m
CONFIG_BCMA=m
CONFIG_SSB=m
CONFIG_MODULES=y
CONFIG_MODULE_UNLOAD=y
CONFIG_MODULE_COMPRESS=y
CONFIG_MODULE_COMPRESS_ZSTD=y
CONFIG_MODULE_SIG=y
CONFIG_MODULE_SIG_ALL=y
CONFIG_MODULE_SIG_HASH="sha512"
# CONFIG_MODULE_SIG_FORCE is not set
CONFIG_SECURITY_LOCKDOWN_LSM=y
CONFIG_LOCK_DOWN_IN_SECURE_BOOT=y
CONFIG_LOCK_DOWN_KERNEL_FORCE_NONE=y
```

Notes:
- `rfkill` is compiled in (`=y`), so there is no `rfkill.ko`; the userspace `rfkill` CLI is still absent from the live environment.
- There is no Kconfig option for the out-of-tree `wl` / broadcom-sta driver; `wl` is absent from the official ISO.
- Despite `CONFIG_MODULE_COMPRESS_ZSTD=y`, the shipped kernel modules on the ISO are uncompressed ELF `.ko` files (`file cfg80211.ko` reports `ELF 64-bit LSB relocatable`).
- `CONFIG_MODULE_SIG_FORCE` is unset, so unsigned modules can load on a non-Secure-Boot system (kernel taint). Under UEFI Secure Boot, `CONFIG_LOCK_DOWN_IN_SECURE_BOOT=y` activates lockdown, so unsigned `wl.ko` would be rejected unless signed/enrolled.

### 3.2 Initramfs (`/boot/initrd.img`)

| Fact | Value |
|---|---|
| Size / SHA-256 | 55,393,622 bytes / `34fc036b8ce066b857f89f67c2c51e1beb6b39e6e668b5a1c3b2fb39123ba6fc` |
| Format | single Zstandard-compressed cpio archive (9,244 cpio entries; 2,912 regular files; 350 MB extracted) |
| Main script | `/init` (451 lines, `/bin/sh`) |
| Module tree | `/lib/modules/7.0.14-30-pve/` — 2,759 `.ko` files + `modules.dep`, `modules.alias`, `modules.builtin*`, `modules.order`, `modules.softdep` |
| Wireless modules present | `kernel/drivers/bcma/bcma.ko`, `kernel/drivers/ssb/ssb.ko` only |
| Wireless modules absent | `cfg80211`, `mac80211`, `brcmfmac`, `brcmutil`, `brcmsmac`, `b43`, `b43legacy`, `wl` |
| Firmware | `/lib/firmware/` — 103 files, 16 MB; no `brcm/`, `iwlwifi/`, `ath*`, `rtw*` directories |
| Other | `/etc` is empty; no `modprobe.d` files; `/bin` (93 entries) and `/sbin` (72 entries) are busybox-style tools plus libraries under `/lib/x86_64-linux-gnu` |

`/init` boot sequence:

1. Parses kernel cmdline (`proxdebug`, `console=`).
2. Sets up `/proc`, `/sys`, `efivarfs` (EFI), `devtmpfs`; registers `/sbin/mdev` as hotplug helper; modprobes `simplefb`, `msdos`, `isofs`.
3. Scans every `/sys/devices/*/modalias`, resolves aliases with `modprobe -q -R "$alias"`, then loads modules in PCI class order: bridge `06`, display `03`, storage `0101/0106/0107/0100/01`, network `02`, then all remaining, plus `usb-storage uas usbhid usbkbd hid_generic mac_hid virtio_blk`.
4. Finds the installation medium by mounting candidate devices read-only as iso9660 and checking the expected `.pve-cd-id.txt`; also supports `/proxmox.iso` inside the initrd image.
5. Mounts `/mnt/pve-base.squashfs` on `/mnt/.base` and `/mnt/pve-installer.squashfs` on `/mnt/.installer`, mounts a tmpfs on `/mnt/.workdir`, then mounts an overlay:
   ```text
   lowerdir=/mnt/.installer:/mnt/.base
   upperdir=/mnt/.workdir/upper
   workdir=/mnt/.workdir/work
   target=/mnt/.installer-mp
   ```
   The installer squashfs therefore overrides the base squashfs.
6. Bind-mounts `/mnt` (the ISO) to `/mnt/.installer-mp/cdrom`, copies `/etc/hostid` and `/.cd-info` into the overlay, and `switch_root`s to `/mnt/.installer-mp`, executing `/sbin/unconfigured.sh` as PID 1 (GUI/TUI selection is decided later in `unconfigured.sh`).
7. If no installer squashfs is present, falls back to a normal `switch_root` rescue boot.

**Implication:** initrd modules/firmware only exist before `switch_root`. The live installer environment gets its modules and firmware from the overlay of `pve-installer.squashfs` (priority) and `pve-base.squashfs`. Injecting `wl` for installer-time use belongs in `pve-installer.squashfs`; the initrd only needs changes if a module must load before `switch_root` (the official initrd has no `cfg80211`, which `wl` depends on, and no PCI wireless firmware).

---

## 4. Live installer payloads (`pve-installer.squashfs` and `pve-base.squashfs`)

### 4.1 SquashFS superblock parameters (needed for a faithful rebuild)

| Property | `pve-installer.squashfs` | `pve-base.squashfs` |
|---|---|---|
| ISO file size | 686,108,672 bytes | 114,626,560 bytes |
| SHA-256 (ISO file) | `9bbcc0e48587697d59ab66e0a7dd4c32bbcd613cfde6c376a994ceb56c99c1a4` | `d903e63d91cd61fcc9fa83c501960181a6333457413bf21cf603e3cb9ca0fca4` |
| SquashFS version | 4:0 | 4:0 |
| Filesystem size | 686,106,486 bytes | 114,622,696 bytes |
| Compression | zstd, level 19 | zstd, level 19 |
| Block size | 1,048,576 (1 MiB) | 1,048,576 (1 MiB) |
| Inodes | 28,361 | 12,358 |
| Fragments | 1,211 | 221 |
| Options | exportable via NFS, xattrs compressed, duplicates removed | same |
| Extraction | 21,577 regular files | 10,182 regular files |

Rebuild with matching parameters, e.g. `mksquashfs <root> pve-installer.squashfs -comp zstd -Xcompression-level 19 -b 1048576 -xattrs` (verify the resulting superblock with `unsquashfs -s`; preserve ownership and xattrs).

### 4.2 `pve-installer.squashfs` contents

Top-level layout: `/boot`, `/cdrom`, `/etc`, `/rpool`, `/run`, `/target`, `/tmp`, `/usr`, `/var`, `/.xinitrc`, `/.Xdefaults`, `/.spice-vdagent.sh`. Empty `/cdrom`, `/target`, `/rpool` are mountpoints/working locations.

- **dpkg status:** 552 installed packages. Checked absent: `ifupdown2`, `network-manager`, `wpasupplicant`, `iw`, `iwd`, `rfkill`, `wireless-regdb`, `linux-firmware`, `firmware-linux-free`, `firmware-brcm80211`, `firmware-iwlwifi`, `broadcom-sta-dkms`, `dkms`, `build-essential`. Present: `iproute2 6.15.0-1`, `isc-dhcp-client`, `systemd 257.13-1~deb13u1`, `apt`, `perl`, `iproute2`, `chrony`, `dbus`, GTK3/WebKit2 stack, Openbox/X11.
- **Kernel modules:** `/usr/lib/modules/7.0.14-30-pve/` — 5,343 uncompressed `.ko` files, plus `modules.dep`, `modules.dep.bin`, `modules.alias`, `modules.alias.bin`, `modules.builtin*`, `modules.order`, `modules.softdep`, `modules.devname`, `modules.symbols*`, `modules.weakdep`, and `zfs/`.
  - Present wireless modules:
    - `kernel/net/wireless/cfg80211.ko`
    - `kernel/net/mac80211/mac80211.ko`
    - `kernel/drivers/net/wireless/broadcom/brcm80211/brcmfmac/brcmfmac.ko` (plus `bca/cyw/wcc` variants)
    - `.../brcmutil/brcmutil.ko`, `.../brcmsmac/brcmsmac.ko`
    - `kernel/drivers/net/wireless/broadcom/b43/b43.ko`, `b43legacy/b43legacy.ko`
    - `kernel/drivers/bcma/bcma.ko`, `kernel/drivers/ssb/ssb.ko`
    - `mt76`, `iwlwifi`, `iwlmvm`, `ath9k`, `ath10k_core`, `ath11k`, `ath12k`, `rtw88_core`, `rtw89_core`
  - `wl.ko` is absent; `rfkill.ko` is absent because `CONFIG_RFKILL=y`.
- **Firmware payload:** `/usr/lib/firmware/` has 3,589 regular files + 2,243 symlinks (644 MB) and is **not tracked by dpkg** (no firmware package appears in the installer's dpkg status; `pve-installer.squashfs` simply ships the files).
  - `/usr/lib/firmware/brcm/` contains 54 regular files, including `bcm43xx-0.fw`, `bcm43xx_hdr-0.fw`, `brcmfmac43143*.bin`, `4329`, `4330`, `4334`, `4335`, `4339`, `43430`, `43455`, `4350`, `43569`, `4356`, `4358`, `43602-pcie*.bin`, `4366b/c-pcie.bin`, `4371`, `4373`, etc.
  - No `brcmfmac4360` / `43a0` firmware exists in this directory (the `wl` driver embeds its own firmware; `brcmfmac` does not support BCM4360).
- **modprobe.d:** `/usr/lib/modprobe.d/blacklist_proxmox-kernel-7.0.14-30-pve.conf` (watchdog blacklist) and `/usr/lib/modprobe.d/proxmox_prevent_autoload_proxmox-kernel-7.0.14-30-pve.conf` (network protocol aliases disabled). No `/etc/modprobe.d` directory in the squashfs.
- **Installer binaries/scripts:**
  - `/usr/sbin/unconfigured.sh` — 471 lines, 14,552 bytes (live-env PID 1 script).
  - `/usr/bin/proxinstall` — 81,237 bytes, Perl/GTK3 graphical installer.
  - `/usr/bin/proxmox-tui-installer` — stripped x86-64 ELF (Rust; embeds `proxmox-installer-types-0.3.1`, `proxmox-network-types-1.2.1`).
  - `/usr/bin/proxmox-auto-installer`, `/usr/bin/proxmox-post-hook`, `/usr/bin/proxmox-fetch-answer` — stripped x86-64 ELF binaries.
  - `/usr/bin/proxmox-low-level-installer` — 5,588-byte Perl script (`dump-env`, `dump-udev`, `start-session`, `start-session-test`).
  - `/usr/sbin/dhclient`, `/usr/sbin/dhclient-script`, `/usr/sbin/rdnssd`.
  - Perl modules under `/usr/share/perl5/Proxmox/`: `Install.pm` (1,888 lines), `Install/{Config,ISOEnv,RunEnv,StorageConfig}.pm`, `Sys/{Block,Command,File,Net,Udev,ZFS}.pm`, `UI/{Base,Gtk3,StdIO}.pm`, `UI.pm`, `Log.pm`, `Sys.pm`.
  - HTML help/template pages under `/var/lib/proxmox-installer/html/`: `license.htm`, `page1.htm`, `country.htm`, `passwd.htm`, `ipconf.htm`, `ack_template.htm`, `pve/extract1-license.htm`, `pve/extract2-rulesystem.htm`, `pve/extract3-spam.htm`, `pve/extract4-virus.htm`, `fail.htm`, `success.htm`, `nohds.htm`, `nonics.htm`, product subdirectories, plus `locale-info.json`.
  - `/boot/vmlinuz-7.0.14-30-pve`, `/boot/config-7.0.14-30-pve`, `/boot/System.map-7.0.14-30-pve`.

### 4.3 `pve-base.squashfs` contents

- Base Debian root template (204 dpkg-installed packages): usrmerge symlinks `/bin -> usr/bin`, `/lib -> usr/lib`, `/sbin -> usr/sbin`, `/lib64 -> usr/lib64`; includes `systemd`, `initramfs-tools`, `apt`, `iproute2`, `debconf`, `login`, `passwd`.
- No `/usr/lib/modules`, no `/usr/lib/firmware`, no `ifupdown2`, no wireless tools, no DHCP client.
- `/etc/network/` contains only `if-up.d/chrony` and `if-post-down.d/chrony`; `/etc/network/interfaces` is **not** in the base squashfs (the installer generates it).
- `/etc/apt/sources.list.d/debian.sources`:
  ```text
  Types: deb
  URIs: http://deb.debian.org/debian/
  Suites: trixie trixie-updates
  Components: main contrib non-free-firmware
  Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

  Types: deb
  URIs: http://security.debian.org/debian-security/
  Suites: trixie-security
  Components: main contrib non-free-firmware
  Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
  ```
  plus `/etc/apt/sources.list.d/ceph.sources` (`https://enterprise.proxmox.com/debian/ceph-tentacle trixie enterprise`). **`non-free` is not enabled** (so `broadcom-sta-dkms` is not installable from the default target Debian components).
- `/etc/modprobe.d/` is empty; `/etc/modules-load.d/modules.conf -> ../modules`.
- `/etc/resolv.conf` exists in the base but is overwritten by the installer with the static `search <domain>` / `nameserver <dns>` config.

---

## 5. Live installer runtime and networking path

### 5.1 Boot into the live environment (`usr/sbin/unconfigured.sh`)

`unconfigured.sh` is executed as PID 1 after `switch_root`. Key behavior in order:

1. Parses `/proc/cmdline`: `proxdebug`/`proxmox-debug`, `proxtui`/`proxmox-tui-mode`, `proxauto`/`proxmox-start-auto-installer`, serial consoles (`console=ttyS*`/`ttyAMA*`), and optional `proxmox-vlan=<id>`.
2. Mounts `/proc`, `/sys`, `efivarfs` (EFI), tmpfs `/run`, creates `/run/proxmox-installer`; loads `psmouse`, `sermouse`, `usbhid`, `dm_mod`.
3. Starts `systemd-udevd` itself (`start_udevd`): cleans udev DB, starts the daemon, triggers subsystem/device add events, waits with `udevadm settle`. This is the point at which a properly installed module tree (`modules.alias`/`modules.dep`) in the overlay can autoload `wl`.
4. Mounts `/dev/shm` and `/dev/pts`.
5. Starts `dbus-daemon --system` (required before `iwd` could be started).
6. **Wireless hook:** `handle_wireless()` is called **only when `proxdebug` is set**. It scans `/sys/class/net/*/wireless`; if `/usr/libexec/iwd` is executable it starts it and prints "wireless device(s) found, starting iwd; use 'iwctl' to manage connections (experimental)", otherwise prints "wireless device found but iwd not available, ignoring". Neither `/usr/libexec/iwd` nor `/usr/bin/iwctl` exists in the squashfs. The FIXME comment states it is crude and does not copy iwd config to the target.
7. Installs busybox tool symlinks, configures console, optionally starts a debug shell on tty9 (`proxdebug`).
8. For automatic installs, appends custom DHCP options (code 250 manifest URL, code 251 cert fingerprint) to `/etc/dhcp/dhclient.conf`.
9. VLAN handling: `live_vlan_id` comes from `proxmox-vlan=` or from `proxmox-fetch-answer vlan-id` when `/cdrom/auto-installer-mode.toml` exists. `setup_live_vlan_links` creates `live<ifindex>.<vid>` VLAN links on interfaces with a device and ARPHRD type 1 (Ethernet).
10. **DHCP (stock):** runs `dhclient -v $live_vlan_links` (or all links when no VLAN links were created). There is no DHCP attempt on wireless association because association is never started outside the debug hook. **Proxmox Wi-Fi Edition modification (T8/T9 F5):** `iso/inject-live-dhcp.sh` patches this block in the live overlay so the pre-GUI probe only includes wired Ethernet links (ARPHRD type 1 without `/sys/class/net/<dev>/{wireless,phy80211}`; explicit VLAN links from `proxmox-vlan=` are unchanged), is bounded with `timeout 30`, and treats DHCP failure/timeout as non-fatal (`... || echo "DHCP failed or timed out ($?), continuing."`). This prevents ISC dhclient from aborting on non-Ethernet devices such as the mac80211_hwsim monitor interface (type 803) or stalling on unassociated wireless interfaces, so Wi-Fi-only hosts reach the installer GUI. See `docs/iso-build.md` §9.
11. Starts `rdnssd --merge-hook /etc/rdnssd/merge-hook` for IPv6 DNS, sends IPv6 router solicitations with `rdisc6` on up interfaces, sleeps 2 s, starts `chronyd`.
12. Starts a root shell on tty3 (`/sbin/agetty -a root --noclear tty3`), lowers printk level.
13. Runs `/usr/bin/proxmox-low-level-installer dump-env`, which writes `/run/proxmox-installer/iso-info.json` and `/run/proxmox-installer/run-env-info.json`.
14. Selects the frontend:
    - `proxtui`: runs `/usr/bin/proxmox-tui-installer`.
    - `proxauto`/`proxmox-start-auto-installer`: runs `proxmox-low-level-installer dump-udev` (writes `run-env-udev.json`), creates `/run/automatic-installer-answers` mode 0600, obtains answers via `proxmox-fetch-answer` (or drops to a debug shell if `/cdrom/auto-installer-mode.toml` is absent), runs `proxmox-auto-installer`, then `proxmox-post-hook` after success.
    - Default: `xinit`, which via `/.xinitrc` starts openbox and `/usr/bin/proxinstall`.
15. After install/reboot handling: stops networking if `/etc/init.d/networking` exists, stops udev, deactivates swap, unmounts `/target`, kills remaining processes, unmounts ISO9660, ejects/reboots (or powers off if auto-installer requested it).

### 5.2 Network discovery (`Proxmox::Install::RunEnv` + `Proxmox::Sys::Net`)

- `query_installation_environment()` returns: `arch`, `country`, `kernel_cmdline`, `total_memory`, `hvm_supported`, `cpu_vendor_id`, `secure_boot`, `boot_type` (`efi`/`bios`), `default_zfs_arc_max`, `disks`, and `network => { interfaces, routes, dns, vlan_id }` (plus hostname from DHCP if available).
- `Proxmox::Sys::Net::query_netdevs()` runs `ip --details --json address show` and records every non-`lo` interface that has a MAC address: `index`, `name`, `mac`, `state`, `driver`, `addresses` (only when operstate is `UP`), and `pinned_id` when `ip_link_is_physical()` is true.
- `ip_link_is_physical()` requires `link_type eq 'ether'` and no `linkinfo.info_kind` (virtual interfaces are excluded; VFs are excluded via `iface_is_vf`). A wireless interface created by `wl` normally satisfies this test, so a `wlan*`/`wlx*` NIC will appear in the installer NIC list once a driver creates it — but nothing in the stock flow associates it with an SSID or manages its link state.
- `routes`, `dns`, and `vlan_id` supply defaults for the GUI/auto installers. `ipconf` defaults are `192.168.100.2/24`, gateway `192.168.100.1` (or the live default gateway), DNS from the live interface route/DNS or the gateway.
- Network pinning writes systemd `.link` files from `/usr/local/lib/systemd/network/50-pmx-<name>.link` using the template:
  ```text
  [Match]
  MACAddress=%s
  Type=ether

  [Link]
  Name=%s
  ```
  Stock PVE 9.3-1 emits `Type=ether` for every NIC, including wireless ones. Wireless netdevs have `DEVTYPE=wlan`, so udev never applies an `ether` pin to `wlan*`; T6 therefore corrects only that `Type=` line to `Type=wlan` when adopting a stock pin for the Wi-Fi MAC, and writes `Type=wlan` in its own `/etc/systemd/network/10-proxmox-wifi.link` (`docs/wifi-host-networking.md`).

### 5.3 Graphical installer (`/usr/bin/proxinstall`)

Steps in `@steps` (order matters for inserting a Wi-Fi stage):

| # | `step` | HTML/help page | Function | Notes |
|---|---|---|---|---|
| 1 | `intro` | `license.htm` | `create_intro_view` | EULA/license, memory and KVM capability checks |
| 2 | `intro` | `page1.htm` | `create_hdsel_view` | Target disk/filesystem selection |
| 3 | `country` | `country.htm` | `create_country_view` | Country/timezone/keymap |
| 4 | `password` | `passwd.htm` | `create_password_view` | Root password, admin email, SSH keys |
| 5 | `ipconf` | `ipconf.htm` | `create_ipconf_view` | Management network |
| 6 | `ack` | `pve/ack_template.htm` + `pve/page1.htm` etc. | `create_ack_view` | Summary, auto-reboot checkbox, writes redacted `config-ack.json` |
| 7 | `extract` | — | `create_extract_view` | Calls `Proxmox::Install::extract_data()` directly |

`create_ipconf_view()` (line 791 of `/usr/bin/proxinstall`):

- Reads `RunEnv` network state; selects IPv4 gateway first, else IPv6.
- Displays a GTK form: **Management Interface** combo (each NIC shown with an UP dot, name, MAC, driver; sorted by kernel ifname), **Hostname (FQDN)**, **IP address (CIDR)** (address + netmask entries), **Gateway**, **DNS Server**, and an **Advanced Options** button.
- Advanced Options (9.3 additions): interface name pinning (`network_interface_pin_map`), management bond (`mngmt_bond`: ≥2 members, mode, hash policy, primary interface), management VLAN (`mngmt_vlan`: enabled/vid).
- Validation requires hostname FQDN, a valid CIDR address/mask, gateway and DNS of the same IP version as the address. It stores `mngmt_nic`, `hostname`, `domain`, `cidr`, `gateway`, `dns`, and writes them into `Proxmox::Install::Config`.
- **Only static management addressing is exposed.** The GUI defaults/prefills from live DHCP/RA state but never writes a DHCP management configuration to the target. There is no SSID, PSK, scan, supplicant or wireless selection UI.
- Selecting a management NIC records `mngmt_nic` and auto-fills gateway/DNS/address from that interface's current live state. This works for a wireless interface only after it is associated and has an IP in the live environment.
- `create_ack_view()` builds the summary from the config, writes `/run/proxmox-installer/config-ack.json` (redacted, mode 0600), renders `ack.htm`, and its Next handler clears disabled pinning/bond settings then calls `create_extract_view()`.
- `create_extract_view()` calls `Proxmox::Install::extract_data()` in-process, shows progress/`success.htm` or `fail.htm`, and prints the management URL as `https://<ip>:<port>` (PVE port 8006, from `ISOEnv.pm` product config).
- There is **no `first_boot` or Wi-Fi code in `proxinstall`** (verified by grep on the clean tree).

### 5.4 TUI, automatic installer and configuration schema

- Both `proxmox-tui-installer` and `proxmox-auto-installer` are compiled Rust ELF binaries (crate versions embedded: `proxmox-installer-types-0.3.1`, `proxmox-network-types-1.2.1`). They do not contain a Wi-Fi/SSID/WPA configuration model (keyword scan finds only bond/VLAN/management interface/network keywords).
- Both frontends talk to `/usr/bin/proxmox-low-level-installer` over stdin/stdout JSON (`start-session`): `proxmox-low-level-installer` calls `Proxmox::Install::Config::merge($config)` with the JSON config, redacts it for logging, writes the full config to `/tmp/low-level-config.json` (mode 0600) for `proxmox-chroot`/post-hook use, and runs `Proxmox::Install::extract_data()`.
- `Proxmox::Install::Config::merge()` **croaks on unknown keys** (`croak "unknown key '$k'"`). Adding new configuration keys for a Wi-Fi stage therefore requires updating `Config.pm` and both compiled frontends (or storing Wi-Fi state outside `Config.pm`, e.g. in live files consumed by an `extract_data` hook).
- Current `Config.pm` initial keys include: `autoreboot`, `filesys`, `hdsize`, `swapsize`, `maxroot`, `minfree`, `maxvz`, `zfs_opts`, `btrfs_opts`, `target_hd`, `disk_selection`, `existing_storage_auto_rename`, `country`, `timezone`, `keymap`, `root_password`, `mailto`, `root_ssh_keys`, `subscription_key`, `mngmt_nic`, `mngmt_bond`, `mngmt_vlan`, `network_interface_pin_map`, `hostname`, `domain`, `cidr`, `gateway`, `dns`, `target_cmdline`, `first_boot`.
- TUI network screen exposes Management interface, Hostname (FQDN), IP address (CIDR), Gateway, DNS, interface name pinning, Management Bond and Management VLAN. It has no wireless fields.
- Auto-installer answer schema (from binary strings/types): `AutoInstallerConfig` with `global`, `network`, `disk-setup`, `post-installation-webhook`, `first-boot`; `NetworkConfig` is internally tagged with `from-dhcp` or `from-answer` (from-answer fields include hostname/domain, CIDR, gateway, DNS, interface name pinning, bond, VLAN); no wireless/SSID/WPA variant exists.
- Auto-installer `first-boot` support: `FirstBootHookInfo`, `FirstBootHookSourceMode` (`from-url`, `from-iso`), `FirstBootHookServiceOrdering` (`before-network`, `network-online`, `multi-user`), and error strings such as "failed loading first-boot executable from ISO (was ISO prepared with `--on-first-boot` specified?)". This is the only frontend that exposes the first-boot hook in 9.3-1.

---

## 6. Installation flow, installed-system layout and persistence hooks

### 6.1 `Proxmox::Install::extract_data()` (the core install pipeline)

Verified in `installer-sqfs/usr/share/perl5/Proxmox/Install.pm` (1,888 lines; `extract_data` starts at line 988):

1. Reads `ISOEnv` (`locations.iso = /cdrom`, `locations.lib = /var/lib/proxmox-installer`, `pkg = /cdrom/proxmox/packages/`) and `RunEnv`. Target root is `/target` (or the ZFS root dataset for ZFS installs).
2. Optionally prepares disk/filesystem (ext4/LVM/ZFS/Btrfs), mounts `/target`.
3. Extracts the base root filesystem: `unsquashfs -f -dest /target /cdrom/pve-base.squashfs`, using `/cdrom/proxmox/pve-base.cnt` (12,363) for progress.
4. Bind-mounts the package directory: `/cdrom/proxmox/packages` → `/target/tmp/pkg`.
5. Writes target basics: `/etc/hosts`, `/etc/hostname`, optional systemd `.link` pinning files for physical NICs, **`/etc/network/interfaces` via `generate_ifupdown2_config()`** (line 1362), `/etc/resolv.conf` (`search $domain` + `nameserver $dns`), `/etc/fstab`, machine-id, hostid.
6. Diverts target `/usr/sbin/update-grub` and `/usr/sbin/update-initramfs` to `/bin/true` while `dpkg` unpacks/configure packages (they are restored before the final bootloader/initramfs step).
7. **Target package installation:** iterates over `${proxmox_cddir}/proxmox/packages/*.deb` in Perl glob order (the `Packages` index is not parsed by this code). It skips conditional packages by filename:
   - `grub-pc_` unless BIOS boot on x86;
   - `grub-efi-amd64_` unless arch amd64; `grub-efi-arm64_` unless arch arm64;
   - `grub-efi-(amd64|arm64)_` and `^proxmox-grub` unless EFI boot;
   - `^proxmox-secure-boot-support_` unless Secure Boot is active;
   - `^proxmox-first-boot` unless a subscription key or `first_boot.enabled` requires it;
   - `^amd64-microcode_` unless AMD CPU, `^intel-microcode_` unless Intel CPU.
   For every remaining `.deb` it runs:
   ```text
   chroot /target dpkg [--force-unsafe-io] --force-depends --no-triggers --unpack /tmp/pkg/<deb>
   ```
   then:
   ```text
   chroot /target ifup lo
   chroot /target dpkg [--force-unsafe-io] --force-confold --configure -a
   ```
   There is **no apt dependency resolution**: every needed dependency must already be in the base squashfs or in the same package pool with a valid configure order.
8. Configures timezone, Postfix, aliases, root SSH `PermitRootLogin`, `extended_states`, disables `frr.service` on PVE, sets up first-boot/subscription hooks (see §6.5), writes optional ZFS/Btrfs kernel cmdline snippets.
9. Restores the diverted `update-grub`/`update-initramfs`; identifies the installed kernel suffix by scanning `/target/lib/modules/*` for `(\d+\.\d+\.\d+-\d+(?:-\w+)?-pve)` (here `7.0.14-30-pve`), then runs:
   - `chroot /target /usr/sbin/update-initramfs -c -k 7.0.14-30-pve`
   - for LVM/ext4: `grub-install --target i386-pc --no-floppy --bootloader-id=proxmox <disk>` (BIOS) and/or `prepare_grub_efi_boot_esp(...)` (UEFI);
   - for ZFS/Btrfs: `prepare_proxmox_boot_esp(...)`;
   - `chroot /target /usr/sbin/update-grub`.
10. Sets root password/SSH keys, creates the PMG/PVE configuration (`pmxcfs` DB on PVE), fixes up host identity/NVMe IDs, unmounts `/target` and finishes.

### 6.2 Generated target network configuration (`generate_ifupdown2_config`)

In `Install.pm` line 802, `generate_ifupdown2_config()` builds `/etc/network/interfaces` from `Config` + `RunEnv`:

- Header (for PVE/PMG) with the "autogenerated / use `source` or `source-directory`" comment.
- `auto lo` / `iface lo inet loopback`.
- Management interface (`$ethdev` = `mngmt_nic`, or `bond0` if a management bond is configured with ≥2 members; bond options emitted as `bond-slaves`, `bond-miimon 100`, `bond-mode`, optional `bond-xmit-hash-policy`, optional `bond-primary`).
- For PVE, `ISOEnv.pm` sets `bridged_network => JSON::true`. Therefore the default generated configuration is:
  ```text
  iface <ethdev> inet manual
  auto vmbr0
  iface vmbr0 inet static
      address <cidr>
      gateway <gateway>
      bridge-ports <ethdev>
      bridge-stp off
      bridge-fd 0
  ```
  With a management VLAN (`mngmt_vlan.enabled`), it instead creates `<ethdev>.<vid>` (or `vlan<vid>` if name > 15 chars, with `vlan-raw-device`) as the static interface, and for bridged+VLAN it emits a VLAN-aware `vmbr0` with `bridge-vids 2-4094`. Without bridging (PMG/PBS/PDM `bridged_network=false`), the management interface itself gets `inet static` with `address`/`gateway`.
- All other interfaces from `RunEnv` are emitted as `iface <name> <inet|inet6> manual` (plus `auto <name>` for bond members if bonding is enabled).
- The file always ends with:
  ```text
  source /etc/network/interfaces.d/*
  ```
- No `wpa-*` options, no DHCP method for the management interface, no WPASupplicant/NetworkManager/iwd configuration are generated. Target DNS is static in `/etc/resolv.conf`; no `resolvconf`/`openresolv` is installed on target by default.

**Wi-Fi consequence:** PVE's generated `vmbr0` bridges the management NIC (`bridge-ports <ethdev>`). Bridging a Wi-Fi client interface is not a valid L2 design; a Wi-Fi management interface must not be placed in a Linux bridge. The routed/NAT host+guest design (`host-net/`, `guest-net/`) or a Wi-Fi-aware variant of `generate_ifupdown2_config()` is required instead. `interfaces.d/*` is already sourced, so additive configuration can be dropped there without editing the generated main file (but the generated `vmbr0` stanza over a Wi-Fi NIC must still be suppressed or replaced).

### 6.3 Target package inventory and kernel/firmware facts

`/proxmox/packages/` has 554 `.deb` files and a matching `Packages` index (554 stanzas, each `Filename: ./<deb>`). Selected package facts:

| Package | In `/proxmox/packages` | Version | Notes |
|---|---|---|---|
| `ifupdown2` | yes | `3.3.0-1+pmx14` | Target network manager; includes `address`, `dhcp`, `bridge`, `bond`, `ethtool`, etc. addons (no built-in `wpa` addon; `wpasupplicant` package provides the ifupdown hook) |
| `isc-dhcp-client` | yes | `4.4.3-P1-8` | Target DHCP client |
| `dhcpcd-base` | yes | `1:10.1.0-11+deb13u5` | Present in pool |
| `dnsmasq-base` | **no** | — | Needed for guest NAT DHCP only if guest-net uses dnsmasq |
| `nftables` / `iptables` / `bridge-utils` | yes | `1.1.3-1` / `1.8.11-2` / `1.7.1-4+b1` | Firewall/NAT/bridge tooling |
| `proxmox-firewall` | yes | `1.2.7` | PVE firewall |
| `proxmox-kernel-7.0.14-30-pve-signed` | yes | `7.0.14-30` | 131,388,768-byte deb; 6,903 `.ko` files under `lib/modules/7.0.14-30-pve/`; provides `/boot/vmlinuz-7.0.14-30-pve`, `System.map`, `config`; `Depends: busybox, initramfs-tools | linux-initramfs-tool`; `Provides: linux-image-7.0.14-30-pve-amd64, proxmox-kernel-7.0.14-30-pve` |
| `proxmox-kernel-7.0` / `proxmox-default-kernel` / `proxmox-kernel-helper` | yes | `7.0.14-30` / `2.1.0` / `9.2.2` | Kernel metapackages/helpers |
| `pve-firmware` | yes | `3.18-9` | 270,912,828-byte deb, SHA-256 `ec17ea39…0bc0`; installs firmware under `/lib/firmware` (usrmerge: `/usr/lib/firmware`); **Conflicts/Replaces** `firmware-brcm80211`, `firmware-iwlwifi`, `firmware-linux-free`, `firmware-linux-nonfree`, `firmware-atheros`, etc. |
| `proxmox-first-boot` | yes | `9.2.13` | First-boot hook units; only installed when `needs_first_boot_package()` is true |
| `proxmox-secure-boot-support` | yes | `2.0.9` | Installed only when Secure Boot is active |
| `proxmox-ve` / `pve-manager` | yes | `9.3.0` / `9.3.1` | PVE manager; `pve-manager` ships conffile `/etc/apt/sources.list.d/pve-enterprise.sources` |
| `wpasupplicant` | **no** | — | Required for ifupdown2 `wpa-*` stanzas or standalone supplicant |
| `iw` / `iwd` / `network-manager` | **no** | — | No wireless scanning/association userspace on target |
| `rfkill` | **no** | — | Userspace CLI absent (kernel `rfkill` is built-in) |
| `wireless-regdb` | **no** | — | Signed regulatory.db absent; needed with `CONFIG_CFG80211_REQUIRE_SIGNED_REGDB=y` for full regulatory support |
| `broadcom-sta-dkms` | **no** | — | Proprietary `wl` DKMS source lives in Debian `non-free`, not enabled in target sources |
| `dkms` / `build-essential` | **no** | — | Not installed |
| `proxmox-headers-7.0.14-30-pve` / `proxmox-headers-7.0` | **no** in `/proxmox/packages` (present in `/dists/trixie` repo, see §6.4) | `7.0.14-30` | Kernel headers `/usr/src/linux-headers-7.0.14-30-pve` |
| `firmware-linux-free`, `firmware-brcm80211`, `firmware-iwlwifi` | **no** | — | Cannot be co-installed with `pve-firmware` (Conflicts/Replaces) |

`pve-firmware` contains 117 `/lib/firmware/brcm/` files (e.g. `bcm43xx-0.fw`, `bcm43xx_hdr-0.fw`, `brcmfmac43143*.bin`, `4329`, `4330`, `4334`, `4335`, `4339`, `43430`, `43455`, `4350`, `43569`, `4356`, `4358`, `43602-pcie*.bin`, `4366b/c-pcie.bin`, `4371`, `4373`). It contains **no** `brcmfmac4360` / `43a0` firmware; `wl` embeds its firmware.

Target kernel module tree (`lib/modules/7.0.14-30-pve/` in the kernel deb) includes the same wireless modules as the installer squashfs: `cfg80211`, `mac80211`, `brcmfmac`, `brcmutil`, `brcmsmac`, `b43`, `b43legacy`, `bcma`, `ssb`, `mt76`, `iwlwifi`, `iwlmvm`, `ath9k`, `ath10k_core`, `ath11k`, `ath12k`, `rtw88_core`, `rtw89_core`; no `wl`. Because `CONFIG_RFKILL=y`, no `rfkill.ko`.

### 6.4 On-ISO APT repository (`/dists/trixie`)

- `dists/trixie/Release`: `Origin: Proxmox`, `Label: Proxmox Debian repository`, `Suite: trixie`, `Codename: trixie`, `Architectures: amd64`, `Components: main`, `Date: Wed, 25 Nov 2026 12:34:37 +0000`; lists checksums for `pve/binary-amd64/Packages` and `Packages.gz`. No `InRelease`/`Release.gpg` exists in the tree.
- 327 `.deb` entries (some are symlinks into `/proxmox/packages/`, e.g. `dists/trixie/pve/binary-amd64/pve-firmware_3.18-9_all.deb -> ../../../../proxmox/packages/pve-firmware_3.18-9_all.deb`).
- Contains `proxmox-headers-7.0.14-30-pve_7.0.14-30_amd64.deb` (15,910,244 bytes, SHA-256 `1ef90c57361289f5671c602a29f98e6ebf5d58d09934dbc149d8f4f0ad4f7238`, installs `/usr/src/linux-headers-7.0.14-30-pve/` including `.config`) and `proxmox-headers-7.0_7.0.14-30_amd64.deb` (30,156 bytes meta), plus `proxmox-grub`, `libpve-network-perl`, etc.
- **Not used by the installer:** no reference to `/dists` or `binary-amd64` exists in `proxinstall`, `unconfigured.sh`, `proxmox-low-level-installer` or the Perl modules; `extract_data()` only installs `/proxmox/packages/*.deb`; target apt sources do not include the ISO repo. The dists repo would need explicit `apt` source configuration (and a decision on unsigned local repo trust) to be usable post-install.

### 6.5 Persistence and first-boot hooks present in 9.3-1

- **`proxmox-first-boot` package** (`/proxmox/packages/proxmox-first-boot_9.2.13_amd64.deb`): supplies systemd units only (no main executable):
  - `/lib/systemd/system/proxmox-first-boot-multi-user.service` (runs `/var/lib/proxmox-first-boot/proxmox-first-boot fully-up`, requires pending flag)
  - `proxmox-first-boot-network-online.service` (runs `... network-online`, after `network-online.target`)
  - `proxmox-first-boot-network-pre.service` (runs `... before-network`, before `network-pre.target`)
  - `proxmox-first-boot-subscription.service` + `/usr/libexec/proxmox/proxmox-first-boot-subscription`
  All three hook units check `/var/lib/proxmox-first-boot/pending-first-boot-setup`, run `/var/lib/proxmox-first-boot/proxmox-first-boot <phase>`, and remove the pending flag in `ExecStartPost`.
- **`setup_proxmox_first_boot_service()` in `Install.pm` (line 751):** only runs when `Config::get_first_boot_opt('enabled')` is true. It expects the hook executable already staged at `/run/proxmox-installer/proxmox-first-boot` (the `run` location) and copies it to `/var/lib/proxmox-first-boot/proxmox-first-boot`, creates `pending-first-boot-setup`, chmods the directory `0700`, links `/etc/systemd/system/proxmox-first-boot.service` to `/lib/systemd/system/proxmox-first-boot-$ordering.service`, and enables it in the unit's `WantedBy` directory. `Config::first_boot` supports `ordering_target` values `network-pre`, `network-online`, `multi-user` (default `multi-user`).
- **Who supplies the hook executable:** the graphical `proxinstall` has no `first_boot` code in 9.3-1. The auto-installer supports a `first-boot` answer section with `source: from-url` or `from-iso` (ISO built with `--on-first-boot`; the official 9.3-1 ISO does not contain `/run/proxmox-installer/proxmox-first-boot` or an on-ISO hook), the corresponding `ordering`, and optional auth token; it fetches/stages the executable into `/run/proxmox-installer/proxmox-first-boot`. The `proxmox-post-hook` binary is run by `unconfigured.sh` only in the automatic-installer path, after `proxmox-auto-installer` succeeds.
- **Target initramfs regeneration:** `extract_data()` runs `chroot /target /usr/sbin/update-initramfs -c -k 7.0.14-30-pve` after packages are configured. Module files placed under `/target/lib/modules/7.0.14-30-pve/updates/...` and autoload/blacklist files under `/target/etc/modules-load.d/` or `/target/etc/modprobe.d/` before that point are part of the target root, and the target initramfs is (re)built afterwards. The target initramfs is separate from the live installer's `boot/initrd.img`.
- **Target apt/update persistence:** `pve-manager` ships `/etc/apt/sources.list.d/pve-enterprise.sources`; base `debian.sources` has only `main contrib non-free-firmware`. There is no package-manager hook that preserves custom files, so Wi-Fi files should live under paths PVE does not manage (`/etc/network/interfaces.d/`, `/etc/pve-wifi/`, `/etc/systemd/system/`, `/usr/local/...`) and must survive kernel updates (module rebuild/pinning concern).

---

## 7. Safe extension points and constraints for Proxmox Wi-Fi Edition

These are the concrete, verified edit points. Each later task should keep changes minimal and targeted at these layers.

### 7.1 Broadcom `wl` driver and firmware in the live installer environment

- **Primary injection point:** `pve-installer.squashfs` → `/usr/lib/modules/7.0.14-30-pve/updates/dkms/wl.ko` (or another `updates/` subdirectory), then run `depmod -b <installer-root> 7.0.14-30-pve` so `modules.dep`, `modules.dep.bin`, `modules.alias*`, `modules.symbols*` know about `wl`. The existing `iso/inject-wl-installer.sh` targets exactly this layout.
- **Dependencies already present in the installer squashfs:** `cfg80211.ko` (the only module dependency of `wl`), plus `bcma`, `ssb`, `b43`, `brcmfmac`, etc. `wl` must not be loaded together with conflicting Broadcom drivers; add a blacklist in `/usr/lib/modprobe.d/` (e.g. `/usr/lib/modprobe.d/pve-broadcom-sta-wl.conf` listing `b43`, `b43legacy`, `bcma`, `brcmsmac`, `brcmfmac`, `ssb`, as in `iso/inject-wl-installer.sh`) so `b43`/`brcmfmac`/`bcma` do not claim the PCI function first.
  - In the overlay root, `/usr/lib/modprobe.d` merges files from `pve-installer.squashfs` (higher priority) and `pve-base.squashfs`; placing the blacklist in the installer squashfs is the minimal change.
- **Firmware:** `wl` embeds its own firmware; no `brcmfmac4360` firmware exists in either the installer squashfs or `pve-firmware`. Adding Broadcom firmware files is unnecessary for `wl` (and the generic `brcmfmac43602-pcie.bin` already present is not a BCM4360 driver).
- **Module signing/Secure Boot:** `CONFIG_MODULE_SIG_FORCE` is unset, so an unsigned `wl.ko` loads on a non-Secure-Boot system (kernel taint). `CONFIG_LOCK_DOWN_IN_SECURE_BOOT=y` means UEFI Secure Boot enforces lockdown and rejects unsigned modules; a Secure-Boot-booting target needs a signed `wl.ko` or Secure Boot disabled/MOK enrollment. Do not replace the signed shim/GRUB or signed kernel in the ISO.
- **Userspace tools:** the live environment lacks `iw`, `wpa_supplicant`/`wpa_cli`/`wpa_passphrase`, `iwd`/`iwctl`, `rfkill`, `wireless-regdb`, and NetworkManager. Add the required binaries/libraries to `pve-installer.squashfs` (as unpacked files or packages, e.g. under `/usr/sbin`, `/usr/lib`, `/lib/firmware/regulatory.db*`). `rfkill` is built into the kernel; the userspace CLI is optional for scanning/connecting. `CONFIG_CFG80211_REQUIRE_SIGNED_REGDB=y` means `cfg80211` expects a signed regulatory database from `/lib/firmware/regulatory.db` + `.p7s` (as provided by Debian `wireless-regdb`); without it, regulatory domain remains world-roaming/limited or load fails depending on driver.
- **Initrd (only if pre-`switch_root` load is required):** inject into `boot/initrd.img`'s `/lib/modules/7.0.14-30-pve/` tree and `/lib/firmware`, updating `modules.dep`/`modules.alias` with `depmod` for that root, and add blacklist files under the initrd's `/etc/modprobe.d/` (currently `/etc` is empty). The initrd lacks `cfg80211.ko` and wireless firmware, so `wl` cannot load there unless `cfg80211.ko` and deps are also added. For the standard flow, loading after `switch_root` via the overlay (udev in `unconfigured.sh`) is sufficient and avoids rebuilding two trees.

### 7.2 Wi-Fi installer stage (live environment)

- **Shell-level hook:** `unconfigured.sh` starts udev early (`start_udevd`), starts D-Bus, optionally starts a debug shell, and has a dormant `handle_wireless()` (only under `proxdebug`, requires `/usr/libexec/iwd`). A Wi-Fi stage can:
  - Patch/extend `unconfigured.sh` to load `wl` (if not auto-loaded), start `wpa_supplicant`/`iwd`, scan/connect/verify DHCP before `proxmox-low-level-installer dump-env` so `RunEnv` sees the associated wireless interface with an IP.
  - Or keep `unconfigured.sh` untouched and run a dedicated stage from the GUI/TUI/auto-installer and/or a wrapper before `dump-env`.
- **GUI extension points:** `/usr/bin/proxinstall` contains the step table (`@steps`, line 47) and GTK view functions. Add a Wi-Fi step (or integrate into `create_ipconf_view()`) with a new HTML help page under `/var/lib/proxmox-installer/html/` (static help text is separate from GTK widgets) and Perl helper modules under `/usr/share/perl5/Proxmox/...` (the existing `installer/wifi/proxmox/Proxmox/Install/WiFi.pm` and `proxinstall-wifi.patch` target this structure). The stage must produce a connected live interface and populate `Config` fields (or external state) before `create_ipconf_view()`/`extract_data()`.
- **Configuration schema constraint:** `Proxmox::Install::Config::merge()` rejects unknown keys, and the TUI/auto-installer binaries serialize the same key schema. Introducing new keys in `Config.pm` without modifying those compiled Rust frontends breaks them. Safer options:
  1. Reuse existing keys (`mngmt_nic`, `cidr`, `gateway`, `dns`, etc.) for addressing, and store Wi-Fi-only secrets/SSID in a live state file (e.g. `/run/proxmox-wifi/result.env`, mode 700 directory / 600 files) consumed by an `extract_data()` hook; or
  2. Patch `Config.pm` and accept that TUI/auto installers need matching frontend changes (the compiled binaries cannot be edited without obtaining/rebuilding their Rust sources).
- **Static-only limitation:** `ipconf` validates a static CIDR/gateway/DNS and prefills from the live DHCP lease. Wi-Fi DHCP at install time works for obtaining an IP via `dhclient`, but the target config generated by stock code is always static. A Wi-Fi-specific target configuration (DHCP or static) needs its own target writer (see §7.3).
- **Existing component integration:** `installer/wifi/` (`pwe-wifi-stage.sh`, backend/UI/persist libs, `templates/wifi.htm`, `Proxmox/Install/WiFi.pm`, `proxinstall-wifi.patch`) is designed for `/usr/share/proxmox-wifi/{bin,lib,templates}` plus `/var/lib/proxmox-installer/html/wifi.htm` and `/usr/share/perl5/Proxmox/Install/WiFi.pm`. Target persistence is implemented in the T4 `Install.pm` hook (`extract_data()` after package configure) which delegates to `host-net/bin/pwe-host-net-apply.sh` via `iso/payload/pwe-wifi-payload-apply.sh` when `/run/proxmox-wifi/result.env` exists (`docs/wifi-host-networking.md`); the earlier `host-net/patches/proxinstall-hostnet-hook.patch` was removed as superseded. TUI/auto installers do not run the GUI Wi-Fi stage and have no result, so their network config stays untouched; equivalent Wi-Fi support there would need frontend work.

### 7.3 Persistent host networking on the installed target

- **Hook point:** `extract_data()` in `Proxmox/Install.pm` after `dpkg --configure -a` (which is after `generate_ifupdown2_config()` writes `/target/etc/network/interfaces` at line 1362) and before `update-initramfs`/bootloader finalization. The T4 hook patch invokes `pwe-wifi-payload-apply.sh --target-root /target` there; T6 extends that hook to invoke `host-net/bin/pwe-host-net-apply.sh` when `/run/proxmox-wifi/result.env` exists. Additions are copied into `/target` rather than patching installed packages.
- **Safe target paths:**
  - Wi-Fi drop-in: `/target/etc/network/interfaces.d/zz-proxmox-wifi` (mode 0600), implemented by T6. `/etc/network/interfaces` ends with `source /etc/network/interfaces.d/*`, so ifupdown2 reads it. For ifupdown2, the wireless stanza needs the `wpasupplicant` package installed (its ifupdown hook supplies `wpa-ssid`, `wpa-psk`, `wpa-key-mgmt`, etc.); `ifupdown2` 3.3.0-1+pmx14 itself has no built-in wpa addon.
  - Module autoload/blacklist: `/target/etc/modprobe.d/pve-broadcom-sta-wl.conf` (blacklist b43/b43legacy/b44/bcma/brcm80211/brcmsmac/brcmfmac/brcmutil/ssb) and `/target/etc/modules-load.d/pve-broadcom-sta-wl.conf` (`wl`), installed by the T4 target hook; module at `/target/lib/modules/7.0.14-30-pve/updates/dkms/wl.ko` with regenerated `depmod`.
  - Interface naming: PVE's `.link` pinning mechanism (`/target/etc/systemd/network` or `/usr/local/lib/systemd/network/50-pmx-*.link`, `MACAddress=`; stock pins carry `Type=ether`, which does not match wireless `DEVTYPE=wlan`) can pin the wireless MAC to a stable name; `host-net/` adopts an existing `50-pmx-*.link` for the Wi-Fi MAC when present and corrects its `Type=` line to `Type=wlan` (other lines untouched), otherwise writes `/etc/systemd/network/10-proxmox-wifi.link` with `Type=wlan` for `wlan0`. Pins already `Type=wlan` or without `Type=` are left untouched; other `Type=` values fail closed. See `docs/wifi-host-networking.md`.
  - DNS: stock target writes a static `/etc/resolv.conf` and has no `resolvconf`/`openresolv`. T6 writes `/etc/resolv.conf` from Wi-Fi DNS for the management role (backing up `.pve-static`), enables a POSIX-sh dhclient exit hook for management DHCP, and for an Ethernet-management uplink uses the hook to restore Ethernet resolv.conf and demote the Wi-Fi route after `dhclient-script` rewrites it (`docs/wifi-host-networking.md`). Static uplink DNS is recorded in `host.env` for guest networking.
  - Recovery/status: `/usr/local/lib/proxmox-wifi/` + `/usr/local/sbin` (`proxmox-wifi-{recover,firstboot,repair}`) avoid conflicts with PVE-managed paths; `proxmox-wifi-recover.service` retries failed association/DHCP after `networking.service` and `proxmox-wifi-verify.service` logs status (`docs/wifi-host-networking.md`).
- **Critical bridge constraint:** For PVE (`ISOEnv.pm` `bridged_network => true`), stock `generate_ifupdown2_config()` always emits `vmbr0` bridging the management NIC. Wi-Fi client interfaces cannot be bridged normally. T6 handles a Wi-Fi management install by removing the stock Wi-Fi-only `vmbr0` bridge and moving the management stanza to `interfaces.d/zz-proxmox-wifi` (mode 0600); guest networking uses the T7 routed/NAT `vmbr100` (`guest-net/`). Ethernet management installs keep `vmbr0` over Ethernet untouched and add Wi-Fi as an `interfaces.d` uplink (`docs/wifi-host-networking.md`).
- **Kernel headers/driver package:** target has no headers/dkms/toolchain. Options (to be decided in T3/ISO build):
  - Bundle a prebuilt `wl.ko` packaged as a `.deb` in `/proxmox/packages` (for exact kernel `7.0.14-30-pve`), with `/etc/modprobe.d` and `/etc/modules-load.d` files and `depmod` in its postinst; or
  - Bundle `proxmox-headers-7.0.14-30-pve` (available in ISO `/dists/trixie`), `dkms`, `broadcom-sta-dkms` (from Debian non-free, not present on ISO) and build toolchain, and enable `non-free` in target apt sources. Note the ISO `dists` repo is not configured in target sources and is unsigned (`Release` only); the official `/proxmox/packages` set has no `dkms`/`broadcom-sta-dkms`/headers.
  - Licensing (risk register R4): `wl` is proprietary Broadcom `non-free`; do not commit or redistribute binaries without explicit legal review. Any package placed in `/proxmox/packages` must be dependency-closed because `extract_data()` uses `dpkg --force-depends` with no apt resolution.
- **Target package pair constraints:** do not add `firmware-brcm80211`, `firmware-iwlwifi`, `firmware-linux-free`, or other firmware packages to `/proxmox/packages`: `pve-firmware` (already installed by default) declares `Conflicts`/`Replaces` on them. `wireless-regdb` is not in that conflict list and can be added if needed. Do not name added packages with the reserved prefixes skipped by `extract_data()` (`proxmox-grub*`, `proxmox-first-boot*`, `proxmox-secure-boot-support_*`, `grub-pc_*`, `grub-efi-*_*`).
- **First-boot hook option:** If post-install actions must run on first boot (e.g. network-online provisioning/verification), the `proxmox-first-boot` units are present in the target package pool, but the hook executable must be staged at `/run/proxmox-installer/proxmox-first-boot` and `first_boot.enabled` set in config; only the auto-installer has first-class config for it in 9.3-1, and the official ISO does not ship an `--on-first-boot` executable. A GUI integration would need to write that executable itself and set the config field, or simply drop target files via the `extract_data` hook.

### 7.4 ISO rebuilding and signature constraints

- Rebuild bootable ISO with the exact `xorriso` options captured in §2.1 (volume ID `PVE`, MBR/GPT/APM/HFS+, BIOS El Torito `/boot/grub/i386-pc/eltorito.img`, UEFI `/efi.img` with boot image partition, `-c /boot/boot.cat`, `--grub2-boot-info`). Preserve file modes/ownership and Rock Ridge metadata when modifying the extracted tree; use root (`unsquashfs`/`mksquashfs` as root) or preserve ownership/xattrs for squashfs trees.
- Rebuild `pve-installer.squashfs` with zstd level 19, 1 MiB block size, xattrs and exportable NFS support (`unsquashfs -s` should match §4.1), and `pve-base.squashfs` similarly if modified. Replace the corresponding ISO files; the ISO file sizes/checksums change, so the original Proxmox detached signature no longer applies. Generate new SHA-256 checksums and document that the custom ISO is unsigned by Proxmox.
- If the ISO volume UUID changes, update:
  - `/.disk/<uuid>.uuid` filename,
  - `/efi/boot/grub.cfg` inside the ISO tree **and** the copy inside `/efi.img` (`EFI/BOOT/grub.cfg`); otherwise UEFI boot fails at `search --fs-uuid --set=root`.
  - Alternatively keep `--modification-date=2026112512343700` and the same UUID when rebuilding (xorriso derives the ISO UUID from this timestamp) so the existing `grub.cfg` search continues to match; record whichever choice is used.
- Kernel/initrd boot menu edits go in `/boot/grub/grub.cfg` (shared by BIOS and UEFI). Keep `/boot/linux26` and `/boot/initrd.img` paths and kernel `ramdisk_size=16777216` expectations intact. Do not alter the signed shim/GRUB binaries (`efi/boot/bootx64.efi`, `efi/boot/grubx64.efi`, `boot/grubx64.efi.signed`) or signed kernel package if Secure Boot compatibility is required.
- `dists/trixie/*.deb` duplicates are symlinks into `proxmox/packages`; preserve them or update both locations consistently when adding/replacing packages. Keep `/proxmox/packages/Packages` (and `dists` `Release`/`Packages*` if used) consistent with the `.deb` files. Note `extract_data()` globs `.deb` files directly and does not read `Packages`, but tooling and manifests expect the index to match.

### 7.5 Recommended minimal integration path (summary)

1. Add wireless stack + `wl.ko` + supplicant/iw/rfkill/wireless-regdb and the existing `installer/wifi` + `host-net` payloads to `pve-installer.squashfs`; run `depmod`; add modprobe blacklist.
2. Add a Wi-Fi step/hook to the live installer (GUI via `proxinstall`/`WiFi.pm`/`html/wifi.htm`; shell hook before `dump-env` for association/DHCP; document TUI/auto limits or extend them).
3. Persist target config during `extract_data()` (after `/etc/network/interfaces` generation): `interfaces.d/zz-proxmox-wifi` mode 0600, module autoload/blacklist, DNS hook, firstboot verify service; suppress or avoid bridging the Wi-Fi NIC and use the routed/NAT guest design.
4. Bundle dependency-closed Wi-Fi packages/headers in `/proxmox/packages` (or provide a prebuilt `wl` package + headers), respecting `pve-firmware` conflicts and licensing.
5. Rebuild squashfs with matching options, repack hybrid BIOS/UEFI ISO with the captured xorriso options, keep UUID/grub search consistent, regenerate checksums, and verify boot on QEMU BIOS+UEFI before Mac mini hardware testing.

---

## 8. Verification summary and artifact paths

- Official ISO SHA-256 `cc4fc97b…50bd36` verified against `.sha256` and `SHA256SUMS`; both Trixie and Bookworm OpenPGP signatures verified (`verification exit status: 0`).
- Original ISO remained unmodified and read-only (`mode 0444`); SHA-256 re-checked after all extraction steps.
- Extracted tree integrity: 554/554 `.deb` files matched `proxmox/packages/Packages`; key files (kernel, initrd, squashfs, `Packages`, `proxinstall`, `Install.pm`, `unconfigured.sh`) matched direct streams/ISO re-extraction; squashfs superblocks, boot catalog, EFI images and signatures inspected read-only.
- No ISO, squashfs, initrd, installer payload or target payload was edited; this task only adds documentation (`docs/iso-architecture.md` and the `docs/README.md` index entry).

Investigation transcripts saved for downstream tasks:

- `C:\Users\Connor\AppData\Local\Temp\helix-teamwork\0bc06ea9-7c6d-4ad2-bf74-d3a43b7f0d0c\t2-artifacts\verify-iso.txt` — download, SHA-256, key fingerprint and OpenPGP verification transcript.
- `C:\Users\Connor\AppData\Local\Temp\helix-teamwork\0bc06ea9-7c6d-4ad2-bf74-d3a43b7f0d0c\t2-artifacts\iso-metadata.txt` — `xorriso` PVD, El Torito, hybrid system-area and `as_mkisofs` output.
- `C:\Users\Connor\AppData\Local\Temp\helix-teamwork\0bc06ea9-7c6d-4ad2-bf74-d3a43b7f0d0c\t2-artifacts\t2-inspection-evidence.txt` — clean tmpfs extraction counts, key hashes, 554/554 package verification and squashfs superblocks.
- `C:\Users\Connor\AppData\Local\Temp\helix-teamwork\0bc06ea9-7c6d-4ad2-bf74-d3a43b7f0d0c\t2-artifacts\t2-doc-claims-check.txt` — 67 assertions checking this document's hashes, counts, paths and config lines against a fresh tmpfs extraction (`passed=67 failed=0`).

Scratch locations (outside the repository, not tracked): verified ISO copy and analysis scratch in WSL (`/mnt/g/pwe-t2/`, `/home/conno/pwe-build/t2-iso/`); original ISO payloads are ignored by `.gitignore`.

## 9. Out of scope for this task

- Building or injecting `wl.ko`, adding packages to `/proxmox/packages`, modifying squashfs images, editing boot configs, or rebuilding an ISO — Milestones 3–7.
- Installing Proxmox or running the custom installer on the Mac mini — Milestone 8.
