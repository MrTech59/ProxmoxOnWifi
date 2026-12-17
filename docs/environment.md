# Build Environment Audit — Proxmox Wi-Fi Edition

**Audited:** 2026-12-17 (T1, Milestone 1)
**Scope:** development workstation, Linux build environment, disk headroom, ISO-build/packaging/QEMU/networking dependencies, bootstrap and verification.

## 1. Host limitation: Linux Mint 22.3 is not reachable from this session

The project brief names a Linux Mint 22.3 desktop as the development machine. This worker session runs on the Windows 11 host that holds the repository, and no Linux Mint 22.3 host is reachable:

- No SSH entry for a Mint machine in `~/.ssh/config` (only `Docker` and `AIServer`).
- Tailscale on this host is logged out.
- No VMware VM is running (`vmrun list` reports 0); no WSL distribution named Mint (`wsl -l -v` lists Ubuntu 24.04, Debian 13, Ubuntu-20.04-L [broken VHDX], Ubuntu-26.04, vphone-make, docker-desktop, archlinux).
- Linux Mint 22.3 is based on Ubuntu 24.04 (noble), so the `ubuntu-24.04.tsv` lock targets it, but **Mint version/kernel/architecture, RAM and free disk were not observed on the Mint desktop and are not fabricated here**.

**Action on the Mint desktop** (records the missing facts and verifies the toolchain):

```bash
# On Linux Mint 22.3
cat /etc/os-release
uname -srm
nproc
free -h
df -h . /tmp /var/tmp
cd /path/to/Proxmox-WiFi-Edition
sudo ./build/bootstrap-build-env.sh
./build/check-build-env.sh
```

Record the Mint values in this document and attach the `check-build-env.sh` output. The lock/package list for Mint 22.x is provided and every pinned version was confirmed to exist in the Ubuntu noble archive indexes, but the bootstrap was executed only on Debian 13 (below).

## 2. Environments observed

| Environment | Status | OS / kernel / architecture | Resources |
|---|---|---|---|
| Linux Mint 22.3 desktop | **Not reachable / unverified** | Expected Ubuntu 24.04 (noble) base; actual values pending on-host commands in §1 | Unknown (not observed) |
| WSL2 Debian 13 (`Debian`) | **Verified build environment** | Debian GNU/Linux 13 (trixie, 13.5), kernel `6.18.33.2-microsoft-standard-WSL2` x86_64 | 8 vCPU, 15 GiB RAM, 16 GiB swap |
| Windows 11 host | Session host (not an ISO build environment) | Microsoft Windows 11 Pro `10.0.26300` build 26300, x64 | Ryzen 5 5600X (6 cores / 12 threads), 31.92 GB RAM |
| WSL2 Ubuntu 24.04 (`Ubuntu`) | Reference only; not used for verification | Ubuntu 24.04.4 LTS (noble), kernel `6.18.33.2-microsoft-standard-WSL2` x86_64 | 8 vCPU, 15 GiB RAM; contains prior-run artifacts and pre-existing mixed-version packages |

Notes:

- The WSL `Ubuntu` distribution has a pre-existing `debian-nonfree.list` (Debian trixie `main non-free-firmware`) and some packages from Debian trixie (for example `git 1:2.47.3-0+deb13u1`). It was therefore not used as the verified baseline; WSL Debian 13 matches the Proxmox VE 9.3 Debian 13 base and was cleanly bootstrapped.
- The WSL `Ubuntu` home retains prior-run scratch data outside the repository (`~/pve-build` with the official ISO and extracted trees, `~/pkg`, `~/wlbuild`, `~/insttest`, `~/pve-wifi-patches`). This was left untouched; nothing from it is tracked. The official ISO file there must be checksum-verified in the ISO investigation milestone before reuse. No ISO was extracted or modified during T1.

## 3. Disk space and build areas

| Location | Size | Free | Use |
|---|---|---|---|
| `G:` (repo volume, NTFS; mounted as `/mnt/g` in WSL) | 430 GB | **97.2 GB** (98G in WSL `df`) | Repository checkout and small outputs |
| WSL Debian `/` (`/dev/sde`, dynamic ext4 VHDX) | 1007 GB | **953 GB** after bootstrap (954 GB before) | Recommended Linux build scratch (`~/pwe-build` or another ignored/outside-repo path) |
| `L:` (physical volume backing WSL disk) | 500 GB total | **251.1 GB** | Physical headroom for WSL VHDX growth; bounds actual free space |
| `C:` (system) | — | 12.4 GB | Not used for project artifacts |

An ISO rebuild needs roughly 10–15 GB scratch (official ISO ~1.8 GB, extracted BIOS/UEFI tree and squashfs trees, repacked ISO ~1.9 GB, package/manifest outputs) plus the official ISO download. `L:` (251 GB free) and WSL Debian ext4 (953 GB free) are sufficient; `G:` has 97 GB free and is sufficient for the checkout and modest artifacts. Keep ISO payloads out of Git: `.gitignore` blocks `*.iso`, extracted trees and build output directories.

## 4. Dependency audit

The exact verified package/version set is pinned in `build/versions/debian-13.5.tsv` (50 packages) and `build/versions/ubuntu-24.04.tsv` (same 50 package names, Ubuntu noble versions).

### Required package set (both targets)

```text
git curl wget ca-certificates gnupg patch file rsync unzip jq
xorriso squashfs-tools cpio xz-utils zstd mtools dosfstools genisoimage isomd5sum
grub-common grub-pc-bin grub-efi-amd64-bin isolinux syslinux-common syslinux-utils
qemu-system-x86 qemu-utils ovmf seabios
dpkg-dev debhelper dkms build-essential gcc make bc dwarves
perl libparse-recdescent-perl libterm-readline-gnu-perl dctrl-tools
iproute2 iw wpasupplicant rfkill wireless-regdb dnsmasq-base
shellcheck sbsigntool efitools
```

### Before bootstrap on WSL Debian 13

Already present: `git 2.47.3`, `curl 8.14.1-2+deb13u3`, `wget 1.25.0-2`, `ca-certificates 20250419`, `cpio 2.15+dfsg-2`, `xz-utils 5.8.1-1+deb13u1`, `dpkg-dev 1.22.22`, `gcc 4:14.2.0-1`, `make 4.4.1-2`, `perl 5.40.1-6`, `python3 3.13.5-1`, `build-essential 12.12`, `bc 1.07.1-4`, `patch 2.8-2`, `curl`/`wget` networking basics.

Missing before bootstrap (tool probe): `xorriso`, `mksquashfs`/`unsquashfs`, `zstd`, `mcopy` (mtools), `mkfs.vfat` (dosfstools), `genisoimage`/`isoinfo`, `isomd5sum`/`implantisomd5`, `grub-mkimage`/`grub-mkstandalone`/`grub-mkrescue`, `isolinux.bin`/syslinux modules, `isohybrid`, `qemu-system-x86_64`/`qemu-img`, OVMF/SeaBIOS firmware, `dh` (debhelper), `dkms`, `dwarves`/`pahole`, `libparse-recdescent-perl`, `libterm-readline-gnu-perl`, `dctrl-tools`, `shellcheck`, `gnupg`/`gpg`, `iw`, `wpa_supplicant`, `rfkill`, `wireless-regdb`, `dnsmasq`.

### Installed after bootstrap (WSL Debian 13 verified)

All 50 locked packages installed at their pinned versions. Key tool versions:

| Component | Package version | Tool version |
|---|---|---|
| ISO mastering | `xorriso 1.5.6-1.2+b1` | xorriso 1.5.6 |
| SquashFS | `squashfs-tools 1:4.6.1-1` | mksquashfs 4.6.1 |
| cpio / xz / zstd | `cpio 2.15+dfsg-2`, `xz-utils 5.8.1-1+deb13u2`, `zstd 1.5.7+dfsg-1+deb13u1` | cpio 2.15, xz 5.8.1, zstd 1.5.7 |
| FAT tooling | `mtools 4.0.48-1`, `dosfstools 4.2-1.2` | mcopy 4.0.48, mkfs.vfat 4.2 |
| BIOS/UEFI boot tooling | `isolinux` / `syslinux-common` / `syslinux-utils` `3:6.04~git20190206.bf6db5b4+dfsg1-3.1`; `grub-common` / `grub-pc-bin` / `grub-efi-amd64-bin` `2.12-9+deb13u4` | GRUB 2.12; `/usr/lib/ISOLINUX/isolinux.bin`, `/usr/lib/syslinux/modules/bios/ldlinux.c32`, `/usr/lib/grub/x86_64-efi/*.mod` |
| Media checksums | `genisoimage 9:1.1.11-4`, `isomd5sum 1:1.2.3-5+b8` | isoinfo, isohybrid, implantisomd5 |
| Virtualization | `qemu-system-x86` / `qemu-utils` `1:10.0.13+ds-0+deb13u1`, `ovmf 2025.02-8+deb13u1`, `seabios 1.16.3-2` | QEMU 10.0.13; `/usr/share/OVMF/OVMF_CODE_4M.fd`, `/usr/share/qemu/OVMF.fd` |
| Debian packaging | `dpkg-dev 1.22.22`, `debhelper 13.24.2`, `dkms 3.2.2-1~deb13u1`, `build-essential 12.12`, `gcc 4:14.2.0-1`, `make 4.4.1-2`, `bc 1.07.1-4`, `dwarves 1.30-1` | dpkg-buildpackage/dpkg-deb 1.22.22, dh, dkms 3.2.2, gcc 14.2, pahole |
| Installer/Perl helpers | `perl 5.40.1-6+deb13u1`, `libparse-recdescent-perl 1.967015+dfsg-4`, `libterm-readline-gnu-perl 1.46-1+b3`, `dctrl-tools 2.24-3+b1` | perl 5.40.1 |
| Networking/wireless | `iproute2 6.15.0-1`, `iw 6.9-1`, `wpasupplicant 2:2.10-24+deb13u2`, `rfkill 2.41.5-0+deb13u1`, `wireless-regdb 2026.09.03-1~deb13u1`, `dnsmasq-base 2.91-1+deb13u2` | iw 6.9, wpa_supplicant 2.10, rfkill 2.41.5 |
| QA / Secure Boot | `shellcheck 0.10.0-1`, `sbsigntool 0.9.4-3.2+deb13u1`, `efitools 1.9.2-3.5` | shellcheck 0.10.0, sbsign, efi-readvar |
| Fetch/base tools | `git 1:2.47.3-0+deb13u1`, `curl 8.14.1-2+deb13u7`, `wget 1.25.0-2`, `ca-certificates 20250419+deb13u1`, `gnupg 2.4.7-21+deb13u1`, `patch 2.8-2+deb13u1`, `file 1:5.46-5`, `rsync 3.5.0+ds1-0+deb13u2`, `unzip 6.0-29+deb13u1`, `jq 1.7.1-6+deb13u4` | git 2.47.3, curl 8.14.1 |

For Ubuntu/Mint, `ubuntu-24.04.tsv` carries the noble versions of the same package names (for example `xorriso 1:1.5.6-1.1ubuntu3`, `squashfs-tools 1:4.6.1-1build1`, `qemu-system-x86 1:8.2.2+ds-0ubuntu1.20`, `grub-efi-amd64-bin 2.12-1ubuntu7.3`). All 50 package/version pairs were matched against the Ubuntu noble/updates/security archive metadata on 2026-12-17; they have not yet been installed on the Mint desktop.

### Exact install commands

The verified command is the idempotent bootstrap script (requires root):

```bash
sudo ./build/bootstrap-build-env.sh
```

It runs, for every package not already at the locked version:

```bash
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  --allow-downgrades pkg1=ver1 pkg2=ver2 ...
```

The equivalent unpinned-by-name command (same required package set) is:

```bash
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  git curl wget ca-certificates gnupg patch file rsync unzip jq \
  xorriso squashfs-tools cpio xz-utils zstd mtools dosfstools genisoimage isomd5sum \
  grub-common grub-pc-bin grub-efi-amd64-bin isolinux syslinux-common syslinux-utils \
  qemu-system-x86 qemu-utils ovmf seabios \
  dpkg-dev debhelper dkms build-essential gcc make bc dwarves \
  perl libparse-recdescent-perl libterm-readline-gnu-perl dctrl-tools \
  iproute2 iw wpasupplicant rfkill wireless-regdb dnsmasq-base \
  shellcheck sbsigntool efitools
```

`--allow-drift` on either script is the documented escape hatch if a pinned version has left the archive; it installs missing packages by name and accepts existing version drift.

## 5. Verified bootstrap and check transcript

Environment: WSL2 Debian 13.5 trixie (`wsl.exe -d Debian`), repository at `/mnt/g/Dev/ProxmoxWifiEdition`.

```bash
# Verified from Windows:
wsl.exe -d Debian -u root -- bash -lc \
  'cd /mnt/g/Dev/ProxmoxWifiEdition && bash build/bootstrap-build-env.sh'
wsl.exe -d Debian -- bash -lc \
  'cd /mnt/g/Dev/ProxmoxWifiEdition && bash build/check-build-env.sh'
```

Observed results (raw transcripts saved in the T1 handoff artifacts directory):

- First bootstrap after removing `zstd` and `dosfstools` re-installed the pinned versions (`dosfstools 4.2-1.2`, `zstd 1.5.7+dfsg-1+deb13u1`), printed `Bootstrap complete: 50 locked packages verified.`, exit 0.
- Second bootstrap run printed `All 50 locked packages are already satisfied; nothing to do.`, exit 0 (idempotent).
- `bootstrap-build-env.sh --dry-run` is read-only and reported the same satisfied state.
- `check-build-env.sh`: **`94 passed, 0 failed`** — 39 command checks, 5 boot-asset checks, 50 package pins, plus distribution/lock gates; exit 0.
- Component test runner (`bash tests/run-component-tests.sh`) in WSL Debian: shell syntax checks pass; `installer/wifi` 21 passed / 0 failed; `host-net` 68 passed / 0 failed; `guest-net` 82 passed / 0 failed.

## 6. Tool version pinning and repository hygiene

- `build/versions/debian-13.5.tsv` is the verified lock; `build/versions/ubuntu-24.04.tsv` is the Mint/Ubuntu lock. Both use `package<TAB>version`; `bootstrap-build-env.sh` installs exact `package=version` specs and fails closed if a locked package cannot be installed.
- `check-build-env.sh` verifies distribution, commands (including `/usr/sbin` helpers), boot files and exact package versions. Its output is deterministic and idempotent.
- Update procedure for a lock: run bootstrap/check on a clean environment of that distribution, regenerate the TSV from `dpkg-query`, and commit the updated lock with the verification transcript.
- Windows checkout hygiene: the host Git has `core.autocrlf=true`; `.gitattributes` now sets `* text=auto eol=lf`, so scripts, patches, templates and docs check out LF on every platform. Executable helpers are marked `100755` in Git. ISO/DEB/KO payloads and build outputs are ignored by `.gitignore`.
- The pre-existing WSL `Ubuntu` distribution was not modified in this task; only the WSL `Debian` build environment was bootstrapped.
