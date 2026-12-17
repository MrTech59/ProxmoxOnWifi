# Broadcom BCM4360 Wi-Fi Driver, Firmware and Userspace Manifest (T3 / Milestone 3)

**Date:** 2026-12-17
**Scope:** Proxmox VE 9.3-1 (official ISO `proxmox-ve_9.3-1.iso`, SHA-256 `cc4fc97b9ac3a5712ad5b665195753571923a18e11f5c2ebb113fdc29a50bd36`)
**Target:** Apple Mac mini Late 2014 (`Macmini7,1`), Broadcom BCM4360 (`14e4:43a0`, Apple subsystem `106b:013b`)
**Machine-readable manifest:** [`drivers/wifi-driver-manifest.json`](../drivers/wifi-driver-manifest.json)
**Build environment used for verification:** WSL2 Debian 13.5 (trixie), GCC 14.2.0-19, GNU Make 4.4.1, binutils 2.44, dpkg-deb 1.22.22, repository `/mnt/g/Dev/ProxmoxWifiEdition`.

## 1. Decision summary

| Layer | Selected artifact | Status / evidence |
|---|---|---|
| Proxmox kernel | `7.0.14-30-pve` from `proxmox-kernel-7.0.14-30-pve-signed_7.0.14-30_amd64.deb` | Verified in ISO `boot/config-7.0.14-30-pve` and kernel deb |
| Kernel headers | `proxmox-headers-7.0.14-30-pve_7.0.14-30_amd64.deb`, SHA-256 `1ef90c57…f7238` | Downloaded from Proxmox trixie pve-no-subscription and from ISO `/dists/trixie/pve/binary-amd64`; same hash |
| Driver | Broadcom `wl` (`broadcom-sta` upstream `6.30.223.271`, Debian source `6.30.223.271-30~bpo13+1`) | Builds cleanly for `7.0.14-30-pve`; `wl.ko` SHA-256 `e7399b7a…68b0` |
| Driver patches | Debian patch series 46 patches (already applied in pinned `broadcom-sta-dkms` source); includes 6.15/6.16/6.17/7.1 API and linking fixes | Pinned by `.debian.tar.xz` SHA-256 `b8c3c306…efa1`; no repository-local patches |
| Driver firmware | Embedded in `wl.ko` (`lib/wlc_hybrid.o_amd64`); no external firmware file | `modinfo wl.ko` has no `firmware:` entries; `nm -u wl.ko` has no `request_firmware` |
| Regulatory data | `wireless-regdb` `2026.09.03-1~deb13u1` | Debian-signed `regulatory.db-debian` accepted by `cfg80211` builtin keys (`benh@debian.org`, `sforshee`) |
| Userspace | `wpa_supplicant` `2:2.10-24+deb13u2`, `iw` `6.9-1`, `rfkill` `2.41.5-0+deb13u1`, `wireless-regdb` `2026.09.03-1~deb13u1`; `ifupdown2` wpa-* hooks on target | Existing `installer/wifi` and `host-net` components already target this stack |
| Target package | `pve-broadcom-sta-wl_6.30.223.271-30~bpo13+1+pwe1_amd64.deb` (local build, non-free) | Built and statically verified; **must not be committed or published** |
| Initramfs | No changes required | Official `/boot/initrd.img` has no `cfg80211`/wireless userspace; live root is the squashfs overlay after `switch_root` |

**Unverified until hardware/QEMU testing:** actual `modprobe wl` load on `7.0.14-30-pve`, BCM4360 firmware bring-up, WLAN interface creation, scan and WPA2 association on the Mac mini. See §9.

## 2. Driver choice: why Broadcom `wl` and not an in-kernel driver

In-kernel Broadcom drivers are present in the Proxmox kernel (`BRCMFMAC=m`, `BRCMUTIL=m`, `BRCMSMAC=m`, `B43=m`, `B43LEGACY=m`, `BCMA=m`, `SSB=m`) but do not support BCM4360 on this kernel. Verified from the extracted ISO kernel deb and firmware package:

| Candidate | Verified evidence | Verdict |
|---|---|---|
| `brcmfmac` | `modinfo brcmfmac.ko` exposes 62 PCI aliases and **0** match `43a0`; `pve-firmware` 3.18-9 has 117 `brcm` files but no `brcmfmac4360*`/`43600` firmware (closest are `brcmfmac43602-pcie*`, `4366b/c-pcie`) | Not supported |
| `b43` / `b43legacy` | `modinfo b43.ko` has 19 aliases and 0 direct `43a0` matches; it uses `bcma`/`ssb`; BCM4360 rev-03 AC PHY unsupported (prior field evidence in `docs/compatibility-audit.md`) | Not supported |
| `bcma` | `modinfo bcma.ko` contains `alias: pci:v000014E4d000043A0sv*sd*bc*sc*i*` — it actively claims `14e4:43a0` and must be blacklisted | Conflict, not a Wi-Fi driver |
| `wl` (Broadcom STA) | Module alias `pci:v*d*sv*sd*bc02sc80i*` covers the device; cfg80211 ops include `.scan`, `.connect`, `.disconnect`, `.set_wiphy_params`; builds against the exact PVE headers with matching modversions | **Selected** |
| `xZinio/bcm4360` | Third-party DKMS wrapper still embedding Broadcom microcode; v1.2.2 (2026-09), not hardware-validated for Macmini7,1 | Research only |

All other in-tree wireless drivers (Intel `iwlwifi`, MediaTek `mt76`, Realtek `rtw88`/`rtw89`/`rtl8xxxu`, Qualcomm `ath11k`/`ath12k`, etc.) are irrelevant to the BCM4360 target but remain shipped in the kernel and are untouched.

**Interface naming:** the Debian source applies `03-rename-to-wlan0.patch`, which changes `BRCM_WLAN_IFNAME` to `wlan%d`. The driver registers `wlan0` (or `wlanN`); udev predictable naming may expose it as `wlx<mac>`. Detection must use `/sys/class/net/*/wireless` (as `installer/wifi` does), and the target persistence layer pins the MAC to `wlan0` via `/etc/systemd/network/10-proxmox-wifi.link` (`host-net`).

## 3. Selected Proxmox kernel and headers

| Item | Value |
|---|---|
| Kernel release | `7.0.14-30-pve` (`#1 SMP PREEMPT_DYNAMIC PMX 7.0.14-30 (2026-11-16T21:55Z)`) |
| Signed kernel package | `proxmox-kernel-7.0.14-30-pve-signed_7.0.14-30_amd64.deb`, SHA-256 `4544494cc59991c2ff3da0b413283aacec7916c945a577a7533774b02a937037`, 131,388,768 bytes |
| Kernel meta package | `proxmox-kernel-7.0_7.0.14-30_amd64.deb`, SHA-256 `d3be2bb6de4547c8c9e97b27b937eaa9cd9de948ac7dc096b7fb3bae9190ad1f`; Depends: `pve-firmware`, `proxmox-kernel-7.0.14-30-pve-signed \| proxmox-kernel-7.0.14-30-pve` |
| Headers package | `proxmox-headers-7.0.14-30-pve_7.0.14-30_amd64.deb`, SHA-256 `1ef90c57361289f5671c602a29f98e6ebf5d58d09934dbc149d8f4f0ad4f7238`, 15,910,244 bytes, no Depends, self-contained |
| Headers URLs | `https://download.proxmox.com/debian/dists/trixie/pve-no-subscription/binary-amd64/proxmox-headers-7.0.14-30-pve_7.0.14-30_amd64.deb` or on the ISO at `/dists/trixie/pve/binary-amd64/proxmox-headers-7.0.14-30-pve_7.0.14-30_amd64.deb` |
| Headers install path | `/usr/src/linux-headers-7.0.14-30-pve` (contains `Module.symvers`, `.config`, kbuild scripts) |

Relevant lines from `boot/config-7.0.14-30-pve` / headers `.config` (verified in squashfs and extracted headers):

```text
CONFIG_CFG80211=m
CONFIG_CFG80211_REQUIRE_SIGNED_REGDB=y
CONFIG_CFG80211_USE_KERNEL_REGDB_KEYS=y
CONFIG_CFG80211_CRDA_SUPPORT=y
CONFIG_CFG80211_WEXT=y
CONFIG_MAC80211=m
CONFIG_RFKILL=y
CONFIG_BRCMFMAC=m
CONFIG_BRCMUTIL=m
CONFIG_BRCMSMAC=m
CONFIG_B43=m
CONFIG_B43LEGACY=m
CONFIG_BCMA=m
CONFIG_SSB=m
CONFIG_MODULE_SIG=y
CONFIG_MODULE_SIG_ALL=y
CONFIG_MODULE_SIG_SHA512=y
CONFIG_MODULE_SIG_HASH="sha512"
# CONFIG_MODULE_SIG_FORCE is not set
CONFIG_MODULE_COMPRESS=y
CONFIG_MODULE_COMPRESS_ZSTD=y
CONFIG_SECURITY_LOCKDOWN_LSM=y
CONFIG_LOCK_DOWN_IN_SECURE_BOOT=y
CONFIG_LOCK_DOWN_KERNEL_FORCE_NONE=y
CONFIG_SYSTEM_TRUSTED_KEYS=""
CONFIG_DEBUG_INFO_BTF=y
CONFIG_DEBUG_INFO_BTF_MODULES=y
CONFIG_OBJTOOL=y
```

Notes:

- `rfkill` is built in (`=y`), so there is no `rfkill.ko` module; the userspace `rfkill` CLI is still needed/selected for live and target environments.
- Shipped kernel modules in the ISO and target package are uncompressed ELF `.ko` files despite `CONFIG_MODULE_COMPRESS_ZSTD=y`.
- `CONFIG_MODULE_SIG_FORCE` is unset, so the unsigned `wl.ko` loads with kernel taint on a non-Secure-Boot boot. Under UEFI Secure Boot, `CONFIG_LOCK_DOWN_IN_SECURE_BOOT=y` activates lockdown and rejects unsigned modules (see §8).

## 4. Driver source, patches and reproducible build

### 4.1 Pinned source package

Selected source is the Debian trixie-backports `non-free` package (the upstream version is unchanged since 2016; Debian carries the kernel-compatibility patches):

| Artifact | URL / value |
|---|---|
| `broadcom-sta-dkms_6.30.223.271-30~bpo13+1_amd64.deb` | `https://deb.debian.org/debian/pool/non-free/b/broadcom-sta/broadcom-sta-dkms_6.30.223.271-30~bpo13+1_amd64.deb`, SHA-256 `9ec80b5bbd82dfa3bfc4babdeb5af99b1bbe29902a67547bbaf3c25b4b973a05`, 1,548,192 bytes |
| Debian `.dsc` | SHA-256 `d6c7939c38b9e05d39bf88fb59b99a96d9d2a37165c9347491e03299dd1e5644` |
| Debian `.debian.tar.xz` | SHA-256 `b8c3c30620ca2128be912399dd7cf58a942d18fcdce6a63aa05e9453ec49efa1` (46 patches) |
| Upstream `.orig.tar.xz` | SHA-256 `8b539f173ab7092d34307b6306e22c6380df025a7f2483937374492a7aedb2dc` |
| Prebuilt firmware blob | `lib/wlc_hybrid.o_amd64` (7,350,128 bytes) linked into `wl.ko` |
| License text | `usr/share/doc/broadcom-sta-dkms/copyright` (full Broadcom Software License Agreement) |

### 4.2 Patch series

`build-wl.sh` extracts the patched source tree from the pinned `.deb`; **no repository-local patches are applied**. The Debian patch series is pinned through `.debian.tar.xz`; `debian/patches/series` SHA-256 is `bb97f1202cc4ad87f905f58c87249ecc93b640e0951a51293410dc436fb7665a`. Key kernel-compatibility patches:

| Patch | Purpose |
|---|---|
| `38-build-don-t-use-deprecated-EXTRA_-FLAGS.patch` | Migrate `EXTRA_CFLAGS`/`EXTRA_LDFLAGS` to kbuild variables |
| `39-wl-use-timer_delete-for-kernel-6.15.patch` | `del_timer` → `timer_delete` |
| `41-wl-use-timer_container_of-for-kernel-6.16.patch` | `from_timer` → `timer_container_of` |
| `42-build-dirty-fix-for-the-linking.patch` | `wl.o: override objtool-enabled =` to link the unannotated Broadcom blob on kernel ≥ 6.15 |
| `43-wl-Adapt-to-linux-6.17-cfg80211-changes.patch` | `radio_idx` arguments for `set_wiphy_params`/`set_tx_power`/`get_tx_power` |
| `44-wl-Do-not-flush-system-wide-queue.patch` | Avoid system-wide workqueue flush |
| `46-linux71.patch` | Linux 7.1 build compatibility |

The earlier trixie `6.30.223.271-26` source plus three local patches was tested in this session and **failed** on kernel `7.0.14-30-pve` with `objtool: aes_cbc_encrypt_pad+0x4c: unannotated intra-function call` unless the build disabled delayed objtool. The backports source builds cleanly without that workaround; the obsolete local patch files were removed. Debian sid `6.30.223.271-33` was also tested and builds cleanly, but was not selected because `-30~bpo13+1` targets trixie.

### 4.3 Build procedure and evidence

From the repository checkout in Debian 13 / WSL2 Debian:

```bash
bash drivers/broadcom-wl/build-wl.sh
```

The script:

1. Downloads/caches the pinned headers `.deb` and `broadcom-sta-dkms` `.deb` and verifies both SHA-256 values.
2. Extracts them into fixed `WORK=/var/tmp/pwe-wlbuild`, validates the kernel headers config (`CFG80211=m`, `CONFIG_MODULE_SIG_FORCE` unset), the source version, and that the Debian objtool and `cfg80211` `radio_idx` fixes are present.
3. Builds `wl.ko` with `make KBUILD_DIR=/var/tmp/pwe-wlbuild/kern -j$(nproc)`.
4. Verifies `modinfo` (`vermagic`, `depends: cfg80211`, PCI alias, license), absence of `request_firmware`, and packages the module as a `.deb` via `drivers/broadcom-wl/package-deb.sh`.

Verified output (`/var/tmp/pwe-wlbuild` with the toolchain above):

```text
wl.ko: e7399b7a0230c141baa270468202e101078258ffae027c14af28cabe1ad068b0
       9,941,312 bytes; 2 compiler warnings, 0 errors
pve-broadcom-sta-wl_6.30.223.271-30~bpo13+1+pwe1_amd64.deb:
       SHA-256 52fab5f6fe982f966bd904ebc96976cf6feca0a95cb7d07a9989ae748f71a993
       1,958,864 bytes
```

Two consecutive runs with the same `WORK` path produced identical `wl.ko` and `.deb` bytes; two independent `package-deb.sh` runs produced identical `.deb` bytes (`SOURCE_DATE_EPOCH=1795610077`, file mtimes normalized). The module embeds build paths in DWARF/`__FILE__`, so a different `WORK` path changes the module hash; use the fixed default `WORK=/var/tmp/pwe-wlbuild` for bit-reproducible artifacts. Packaging is deterministic and fails closed if `wl.ko` is missing, targets the wrong kernel, lacks `cfg80211`, or if the Broadcom copyright file is absent.

Module metadata (`modinfo`):

```text
description:    Broadcom STA Wireless driver
license:        MIXED/Proprietary
srcversion:     175752FEFE971305BD79EDD
alias:          pci:v*d*sv*sd*bc02sc80i*
depends:        cfg80211
name:           wl
retpoline:      Y
vermagic:       7.0.14-30-pve SMP preempt mod_unload modversions
parm:           passivemode:int
parm:           wl_txq_thresh:int
parm:           oneonly:int
parm:           piomode:int
parm:           instance_base:int
parm:           nompc:int
parm:           intf_name:string
```

### 4.4 Module dependency chain

- `wl.ko` depends only on `cfg80211.ko` (`depends: cfg80211`). `wl` is a fullmac driver and does not use `mac80211` or `libarc4`.
- `cfg80211.ko` (`/usr/lib/modules/7.0.14-30-pve/kernel/net/wireless/cfg80211.ko`) has `depends: ` empty (its `rfkill` dependency is built-in `CONFIG_RFKILL=y`), license GPL, alias `net-pf-16-proto-16-family-nl80211`, and loads firmware `regulatory.db` + `regulatory.db.p7s`.
- Live overlay module tree already ships `cfg80211.ko`, `mac80211.ko`, `brcmfmac.ko`, `b43.ko`, `bcma.ko`, `ssb.ko`, etc. Only `wl.ko` and its module metadata are missing; `cfg80211.ko` was verified present at the path above.
- Synthetic injection test with the actual PVE kernel module tree and `iso/inject-wl-installer.sh` produced:
  - `updates/dkms/wl.ko: kernel/net/wireless/cfg80211.ko` in `modules.dep`
  - `alias pci:v*d*sv*sd*bc02sc80i* wl` in `modules.alias`
  - `modprobe -d <root> -S 7.0.14-30-pve --show-depends wl` → `insmod .../cfg80211.ko` then `insmod .../updates/dkms/wl.ko`.

### 4.5 Installable target package layout

```text
pve-broadcom-sta-wl (6.30.223.271-30~bpo13+1+pwe1, amd64)
  Depends: proxmox-kernel-7.0 (= 7.0.14-30)
  Recommends: wireless-regdb, wpasupplicant, iw, rfkill
  /lib/modules/7.0.14-30-pve/updates/dkms/wl.ko
  /etc/modprobe.d/pve-broadcom-sta-wl.conf
  /etc/modules-load.d/pve-broadcom-sta-wl.conf   -> "wl"
  /usr/share/doc/pve-broadcom-sta-wl/copyright   -> full Broadcom SLA text
  /usr/share/doc/pve-broadcom-sta-wl/changelog
  postinst/postrm: depmod -a 7.0.14-30-pve 2>/dev/null || depmod -a
  prerm: no-op
```

`/lib` is a usrmerge symlink to `usr/lib` in the target base; `depmod` in postinst updates `modules.dep`, `modules.alias`, `modules.dep.bin` etc. for the installed kernel. `postinst`/`postrm`/`prerm` pass `sh -n`.

### 4.6 Blacklist and autoload rules

Exact module rules (identical in package and live installer script):

```text
# /etc/modprobe.d/pve-broadcom-sta-wl.conf   (target)
# /usr/lib/modprobe.d/pve-broadcom-sta-wl.conf (live installer squashfs)
blacklist b43
blacklist b43legacy
blacklist b44
blacklist bcma
blacklist brcm80211
blacklist brcmsmac
blacklist brcmfmac
blacklist brcmutil
blacklist ssb
```

`bcma` is the critical entry: it explicitly aliases `pci:v000014E4d000043A0...`. Blacklisting does not affect `tg3` (Ethernet fallback).

| Environment | Mechanism |
|---|---|
| Live installer overlay | `depmod -b <root> 7.0.14-30-pve` writes `modules.alias` with `alias pci:v*d*sv*sd*bc02sc80i* wl`; `unconfigured.sh` starts udev and triggers device events after `switch_root`, which autoloads `wl` via the PCI modalias. The Wi-Fi stage may explicitly `modprobe wl` before detection. No `/etc/modules-load.d` is needed in the live environment because systemd-modules-load does not run there. |
| Installed target | `/etc/modules-load.d/pve-broadcom-sta-wl.conf` contains `wl` (systemd-modules-load at boot) plus udev alias autoload through regenerated `modules.alias`; package postinst runs `depmod` for `7.0.14-30-pve`. |

### 4.7 Where files live

| Location | Needed | Reason |
|---|---|---|
| `pve-installer.squashfs` → `/usr/lib/modules/7.0.14-30-pve/updates/dkms/wl.ko` + `/usr/lib/modprobe.d/pve-broadcom-sta-wl.conf` + regenerated depmod metadata | **Yes** | Live environment after `switch_root` is the overlay of `pve-installer` + `pve-base`; Wi-Fi stage runs there |
| `/boot/initrd.img` (`/lib/modules/7.0.14-30-pve`, `/lib/firmware`) | **No** | Official initrd only mounts ISO/squashfs and `switch_root`s; it has no `cfg80211`/wireless userspace and no pre-switch_root network use. Loading `wl` there would require adding `cfg80211` and firmware unnecessarily (see §7.3) |
| Target `/proxmox/packages` pool + installed `/lib/modules/.../updates/dkms/wl.ko`, `/etc/modprobe.d`, `/etc/modules-load.d` | **Yes** | Persistent Wi-Fi after installation and reboot |

## 5. Firmware and regulatory database

### 5.1 Driver firmware: embedded, no external file

The Broadcom STA driver embeds firmware for PCIe chips including BCM4360 in `lib/wlc_hybrid.o_amd64`, linked into `wl.ko`. Evidence:

- `modinfo wl.ko` has **no** `firmware:` entries.
- `nm -u wl.ko | grep -i firmware` returns nothing (no `request_firmware` import).
- `grep -E 'request_firmware|\.hcd'` in the driver source returns no calls; the Debian `broadcom-sta-dkms` package ships no `.hcd` files.
- `pve-firmware` 3.18-9 has 117 `brcm` files but no `brcmfmac4360*`/`43600` firmware; `wl` does not use them.

Therefore **no firmware file is copied for the driver**. Firmware bring-up is proven on hardware by the interface appearing and scanning (see §9); absence of external firmware requests in `dmesg` is expected.

### 5.2 Regulatory database (`wireless-regdb`)

`CONFIG_CFG80211_REQUIRE_SIGNED_REGDB=y` and `CONFIG_CFG80211_USE_KERNEL_REGDB_KEYS=y`. `cfg80211.ko` declares firmware `regulatory.db` and `regulatory.db.p7s` and contains built-in regdb certificate subjects `benh@debian.org` and `sforshee` (verified in its strings alongside `builtin_regdb_keys`).

Selected package:

| Field | Value |
|---|---|
| Package / version | `wireless-regdb` `2026.09.03-1~deb13u1` (all) |
| URL | `https://deb.debian.org/debian/pool/main/w/wireless-regdb/wireless-regdb_2026.09.03-1%7edeb13u1_all.deb` |
| SHA-256 / size | `a38e446ad81bc015c15d99e17af6c76ad1bafe507d2f28b869cbbbba86f94d55` / 12,548 bytes |
| License | ISC |
| Package files | `/usr/lib/firmware/regulatory.db-debian` (6348 B, SHA-256 `7e236caecd939c8ec98be4870bf30422f28ffef2565a38aaaa2d9ddabd0c2641`), `regulatory.db.p7s-debian` (1118 B, SHA-256 `a99178473a425a1e14cf821f18f9aef4c8f2a6582dfdc1d89b31e87b924765e1`), plus `-upstream` variants |
| Selected variant | `debian`, signed by `CN=benh@debian.org`; both `debian` and `upstream` (`CN=wens`) signers are among cfg80211's built-in trusted keys |

Runtime paths:

```text
/lib/firmware/regulatory.db
/lib/firmware/regulatory.db.p7s
```

- **Installed target:** installing the `wireless-regdb` `.deb` runs its `postinst` (`update-alternatives`), creating `/lib/firmware/regulatory.db -> /etc/alternatives/regulatory.db -> /lib/firmware/regulatory.db-debian` and the `.p7s` pair. Target base provides `/usr/bin/update-alternatives` and `/lib -> usr/lib`.
- **Live installer squashfs:** do not depend on `update-alternatives`. Copy `regulatory.db-debian` and `regulatory.db.p7s-debian` to `/usr/lib/firmware/` and create relative symlinks `regulatory.db -> regulatory.db-debian` and `regulatory.db.p7s -> regulatory.db.p7s-debian`. `/lib -> usr/lib` exists in the merged overlay, so cfg80211's `/lib/firmware/regulatory.db` path resolves to these files.

Do **not** add Debian firmware packages (`firmware-brcm80211`, `firmware-iwlwifi`, `firmware-linux-free`, `firmware-linux-nonfree`, etc.): `pve-firmware` 3.18-9 Conflicts/Replaces them.

## 6. Userspace stack and exact package closure

### 6.1 Chosen stack

**`wpa_supplicant` + `iw` + `rfkill` + `wireless-regdb`, with `ifupdown2` + `isc-dhcp-client` (existing Proxmox/target stack).**

- Existing `installer/wifi` invokes `iw`, `wpa_supplicant`, `wpa_cli`, `wpa_passphrase`, `rfkill`, and `dhclient`.
- Existing `host-net` persistence emits ifupdown2 `wpa-*` options and relies on `wpasupplicant`'s ifupdown hooks (`/etc/network/if-pre-up.d/wpasupplicant` → `/etc/wpa_supplicant/ifupdown.sh`, `/usr/sbin/wpa_action`, `/usr/sbin/wpa_cli`).
- **NetworkManager rejected:** not on the ISO/target pool; adds a large dependency closure and conflicts with ifupdown2/Proxmox network management; `wpasupplicant` package Breaks old `network-manager` versions.
- **iwd rejected:** absent from the ISO; `unconfigured.sh`'s dormant `handle_wireless()` expects `/usr/libexec/iwd`, which does not exist; the existing Wi-Fi stage/backend is built around `wpa_supplicant`.

### 6.2 Target packages to add to `/proxmox/packages`

| Package | Version | Arch | File | SHA-256 | Size | Depends |
|---|---|---|---|---|---|---|
| `pve-broadcom-sta-wl` | `6.30.223.271-30~bpo13+1+pwe1` | amd64 | `pve-broadcom-sta-wl_6.30.223.271-30~bpo13+1+pwe1_amd64.deb` (local build) | `52fab5f6fe982f966bd904ebc96976cf6feca0a95cb7d07a9989ae748f71a993` | 1,958,864 | `proxmox-kernel-7.0 (= 7.0.14-30)` |
| `wpasupplicant` | `2:2.10-24+deb13u2` | amd64 | `wpasupplicant_2.10-24+deb13u2_amd64.deb` | `016671b1ff95e71dede3160c73f5929418c4a49ca8423e9a01557c0fd3e87b91` | 1,427,508 | libc6, libdbus-1-3, libnl-3-200, libnl-genl-3-200, libnl-route-3-200, libpcsclite1, libreadline8t64, libssl3t64, adduser |
| `iw` | `6.9-1` | amd64 | `iw_6.9-1_amd64.deb` | `61c0848fe4c98718f1f1ad7526ae4858d91f85e3139f0e723bed4bc2aa729422` | 106,300 | libc6, libnl-3-200, libnl-genl-3-200 |
| `rfkill` | `2.41.5-0+deb13u1` | amd64 | `rfkill_2.41.5-0+deb13u1_amd64.deb` | `a3aa5a05997bed2b306168b0281226300fc816486537fa240861494058adbaad` | 43,944 | libc6, libsmartcols1 (= 2.41.5-0+deb13u1) |
| `wireless-regdb` | `2026.09.03-1~deb13u1` | all | `wireless-regdb_2026.09.03-1~deb13u1_all.deb` | `a38e446ad81bc015c15d99e17af6c76ad1bafe507d2f28b869cbbbba86f94d55` | 12,548 | none |
| `libnl-genl-3-200` | `3.7.0-2` | amd64 | `libnl-genl-3-200_3.7.0-2_amd64.deb` | `8f2f81ef4c6f8636f0b0cb2ff40b3c54a497d121f49c485620ae43c94782cd94` | 18,136 | libnl-3-200 (= 3.7.0-2), libc6 |
| `libpcsclite1` | `2.3.3-1` | amd64 | `libpcsclite1_2.3.3-1_amd64.deb` | `a8bc4725549060d1e696d358e32a3699d947d5381871553a290389830bebccbd` | 55,248 | libc6 |

`wpasupplicant` comes from `https://security.debian.org/debian-security/pool/updates/main/w/wpa/wpasupplicant_2.10-24%2bdeb13u2_amd64.deb` (security pool, package version `2:2.10-24+deb13u2`); archive filenames omit the epoch. Other URLs are in the manifest.

Already present in `/proxmox/packages` (do not duplicate):

| Package | Version | SHA-256 |
|---|---|---|
| `libnl-3-200` | `3.7.0-2` | `ce5c153953016be42def7b105f37d55eae07a9608d1dfe6bcb03cc017fc384cb` |
| `libnl-route-3-200` | `3.7.0-2` | `1c8c95542688996cff8e954583642b10a3bd78b69954f565fda62144c2bc3897` |
| `proxmox-kernel-7.0` | `7.0.14-30` | `d3be2bb6de4547c8c9e97b27b937eaa9cd9de948ac7dc096b7fb3bae9190ad1f` |
| `proxmox-kernel-7.0.14-30-pve-signed` | `7.0.14-30` | `4544494cc59991c2ff3da0b413283aacec7916c945a577a7533774b02a937037` |
| `pve-firmware` | `3.18-9` | `ec17ea39a03dd0f017df9791f17e8d61fe2b8d41e4da129bdc66c5686a0d0bc0` |

Satisfied by `pve-base.squashfs` (204 installed packages): `libc6 2.41-12+deb13u5`, `libdbus-1-3 1.16.2-2`, `libreadline8t64 8.2-6`, `libssl3t64 3.5.9-1~deb13u1`, `libsmartcols1 2.41.5-0+deb13u1`, `adduser 3.152`, `kmod 34.2-2` (`depmod`/`modprobe`), and `dpkg` (`update-alternatives`).

**Dependency closure:** every `Depends` of the seven added packages is satisfied by base, existing pool, or another added package; no apt resolution is required by `extract_data()`'s `dpkg --force-depends` loop. `wpasupplicant`'s `Breaks: network-manager (<< 1.36.4-2~)` is irrelevant because `network-manager` is absent.

### 6.3 Live installer environment (`pve-installer.squashfs`)

The live overlay (`pve-installer` + `pve-base`) currently lacks `wl`, `iw`, `wpa_supplicant`/`wpa_cli`/`wpa_passphrase`, `rfkill`, `libnl*`, `libpcsclite`, and `regulatory.db` (verified by `unsquashfs -ll` listings and dpkg status). It already has `libdbus-1.so.3`, `libssl.so.3`/`libcrypto.so.3`, `libreadline.so.8`, `libsmartcols.so.1`, `libm.so.6`, `libc.so.6` from `pve-base`.

Add these exact files (from the pinned packages above):

```text
# from wpasupplicant
/usr/sbin/wpa_supplicant
/usr/sbin/wpa_cli
/usr/sbin/wpa_action
/usr/bin/wpa_passphrase
# from iw
/usr/sbin/iw
# from rfkill
/usr/sbin/rfkill
# missing shared libraries
/usr/lib/x86_64-linux-gnu/libnl-3.so.200 -> libnl-3.so.200.26.0
/usr/lib/x86_64-linux-gnu/libnl-3.so.200.26.0
/usr/lib/x86_64-linux-gnu/libnl-genl-3.so.200 -> libnl-genl-3.so.200.26.0
/usr/lib/x86_64-linux-gnu/libnl-genl-3.so.200.26.0
/usr/lib/x86_64-linux-gnu/libnl-route-3.so.200 -> libnl-route-3.so.200.26.0
/usr/lib/x86_64-linux-gnu/libnl-route-3.so.200.26.0
/usr/lib/x86_64-linux-gnu/libpcsclite.so.1
/usr/lib/x86_64-linux-gnu/libpcsclite_real.so.1
# regulatory database (debian-signed variant)
/usr/lib/firmware/regulatory.db-debian
/usr/lib/firmware/regulatory.db.p7s-debian
/usr/lib/firmware/regulatory.db -> regulatory.db-debian
/usr/lib/firmware/regulatory.db.p7s -> regulatory.db.p7s-debian
# optional libnl data files
/etc/libnl-3/classid
/etc/libnl-3/pktloc
# driver + module rules + metadata via iso/inject-wl-installer.sh
/usr/lib/modules/7.0.14-30-pve/updates/dkms/wl.ko
/usr/lib/modprobe.d/pve-broadcom-sta-wl.conf
/usr/lib/modules/7.0.14-30-pve/modules.{dep,dep.bin,alias,alias.bin,symbols,symbols.bin,softdep,order,...} (depmod regenerated)
```

`/etc/wpa_supplicant/*` is not required in the live squashfs for `pwe-wifi-stage.sh` (it writes its own temporary supplicant config under `/run/proxmox-wifi`); `wpasupplicant`'s ifupdown hooks are required on the target.

## 7. Integration instructions for T4 (payload integration)

### 7.1 Live installer squashfs

1. Extract `pve-installer.squashfs` in ignored scratch (T2/T8 commands).
2. Run:
   ```bash
   bash iso/inject-wl-installer.sh <extracted-installer-root> /var/tmp/pwe-wlbuild/src/wl.ko
   ```
   It validates `wl.ko` vermagic/dependencies/modalias, installs `usr/lib/modules/7.0.14-30-pve/updates/dkms/wl.ko`, writes `usr/lib/modprobe.d/pve-broadcom-sta-wl.conf`, creates `lib -> usr/lib` if absent, runs `depmod -b`, and fails if `wl.ko` does not resolve to `cfg80211.ko` or the PCI modalias does not map to `wl`.
3. Copy the userspace binaries/libraries/firmware listed in §6.3 from the pinned Debian packages into the extracted installer tree; create the two relative `regulatory.db*` symlinks.
4. Do not modify `/boot/initrd.img` for the standard flow (see §7.3).
5. Rebuild `pve-installer.squashfs` with T2's squashfs parameters (zstd level 19, 1 MiB block, xattrs) when T8 repacks the ISO.

### 7.2 Installed target

1. Add the seven `.deb` files from §6.2 to `/proxmox/packages/`. Keep `pve-broadcom-sta-wl_*.deb` out of Git/publication; build it locally with `build-wl.sh`.
2. Append consistent stanzas to `/proxmox/packages/Packages` (`Filename: ./<file>`, `Size`, `MD5sum`, `SHA1`, `SHA256`) — `extract_data()` globs `.deb` directly and does not parse `Packages`, but the index and tooling must stay consistent. If `dists/trixie` is kept in sync for other tooling, mirror the package entries there as appropriate; not required for installation.
3. Do not add `firmware-brcm80211`, `firmware-iwlwifi`, `firmware-linux-free`, or `firmware-linux-nonfree` (conflict/replace with `pve-firmware`). Do not use prefixes skipped by `extract_data()` (`grub-pc_*`, `grub-efi-*_*`, `proxmox-grub*`, `proxmox-secure-boot-support_*`, `proxmox-first-boot*`); all selected names are safe.
4. During `extract_data()`, the package pool is installed with `dpkg --force-depends --no-triggers --unpack`, then configured with `dpkg --force-confold --configure -a`; `pve-broadcom-sta-wl` postinst runs `depmod -a 7.0.14-30-pve` and `wireless-regdb` postinst runs `update-alternatives`. All dependency relationships are satisfied by base + pool + added packages. The existing target initramfs regeneration (`update-initramfs -c -k 7.0.14-30-pve`) and bootloader steps run after package configuration and do not require changes.

### 7.3 Initramfs decision

The official `/boot/initrd.img` contains no `cfg80211.ko`/`mac80211.ko`/`brcmfmac.ko`/`wl.ko`, no wireless userspace, and its `/init` only mounts the ISO and squashfs overlay and `switch_root`s to `/sbin/unconfigured.sh`. Wi-Fi is configured in the live overlay after `switch_root`; therefore injecting `wl`/firmware into the initramfs is unnecessary and would require also adding `cfg80211` and its dependencies. If a future design needs network before `switch_root`, inject `cfg80211.ko` + `wl.ko` + depmod metadata + `regulatory.db*` into the initrd's `/lib/modules` and `/lib/firmware`; this is documented contingency only, not part of T4.

### 7.4 Persistence handoff to T5/T6

- `wpasupplicant` installed on target supplies the ifupdown2 hooks for `wpa-ssid`, `wpa-psk`, `wpa-key-mgmt`, `wpa-proto`, `wpa-pairwise`, `wpa-group`, `wpa-scan-ssid`, `wpa-driver nl80211` emitted by `host-net`/`installer/wifi`.
- `host-net` writes `/etc/systemd/network/10-proxmox-wifi.link` to pin the wireless MAC to `wlan0`; keep `/etc/network/interfaces.d/zz-proxmox-wifi` mode 0600 and never bridge the wlan NIC into `vmbr0` (use routed/NAT guest design).
- Persistence hooks must not overwrite `/etc/modprobe.d/pve-broadcom-sta-wl.conf` or `/etc/modules-load.d/pve-broadcom-sta-wl.conf` installed by the package.
- Kernel updates change the module directory; prebuilt `wl.ko` is pinned to `7.0.14-30-pve`. Rebuild `pve-broadcom-sta-wl` against the new `proxmox-headers-<new-kernel>` or hold `proxmox-kernel-*` upgrades on Wi-Fi-only nodes.

## 8. Licenses, firmware and redistribution constraints

| Component | License / terms | Redistribution status for this project |
|---|---|---|
| Broadcom `wl` driver (`broadcom-sta`, upstream 6.30.223.271, Debian packaging + patches) | Broadcom Corporation Software License Agreement (`non-free` in Debian). Key clauses: §2.1 reproduce/distribute the Software complete and unmodified only for use with a Broadcom Product; §2.3 distribute under this Agreement with a copy of the Agreement; §2.4 preserve Broadcom notices; §2.6 no reverse engineering. Debian packaging is MIT/public domain. | **Do not redistribute compiled `wl.ko`/`.deb` or a custom ISO containing them without explicit legal review/user approval.** The kernel-compatibility patches modify source; built binaries must be treated as non-redistributable. Reproduce locally with `build-wl.sh`. No binaries in Git. Include the full Agreement (`usr/share/doc/pve-broadcom-sta-wl/copyright`, copied from the Debian package) with any local package. |
| Embedded Broadcom firmware | Same Broadcom Software License Agreement; part of `lib/wlc_hybrid.o_amd64` | Same restriction as the driver; no separate firmware file is extracted or added. Do not publish. |
| `wireless-regdb` | ISC | Redistributable; included via Debian package; retain copyright/docs in published ISO if T12 permits. |
| `wpasupplicant` | BSD-3-clause or GPL-2 (hostapd/wpa_supplicant) | Redistributable. |
| `iw` | ISC | Redistributable. |
| `rfkill` | GPL-2+ (util-linux) | Redistributable. |
| `libnl-3-200`, `libnl-genl-3-200`, `libnl-route-3-200` | LGPL-2.1 | Redistributable. |
| `libpcsclite1` | BSD-3-clause / ISC / MIT | Redistributable. |
| `pve-firmware` | Already part of official Proxmox ISO | Not added by this project; do not add conflicting Debian firmware packages. |

The repo-level rule remains: no `*.ko`, `*.deb`, ISO payloads, or proprietary Broadcom binaries committed. T12 must carry this non-free notice into public docs/release notes and gate any ISO publication containing `wl.ko` on explicit user approval/legal review. Signing `wl.ko` for Secure Boot does not change Broadcom licensing constraints.

## 9. Verification checklist and current evidence

Run these in the live environment (from the installer console/`proxdebug`) and on the installed system. Commands assume the default `wlan0` name; substitute `wlx<mac>` if udev renamed it (`ls /sys/class/net/*/wireless`).

### 9.1 Build/artifact verification (already run in T3 on WSL Debian 13.5)

```bash
# pinned input verification (build-wl.sh does this automatically)
sha256sum /var/tmp/pwe-wlbuild/cache/proxmox-headers-7.0.14-30-pve_7.0.14-30_amd64.deb
# expect 1ef90c57361289f5671c602a29f98e6ebf5d58d09934dbc149d8f4f0ad4f7238
sha256sum /var/tmp/pwe-wlbuild/cache/broadcom-sta-dkms_6.30.223.271-30~bpo13+1_amd64.deb
# expect 9ec80b5bbd82dfa3bfc4babdeb5af99b1bbe29902a67547bbaf3c25b4b973a05
bash drivers/broadcom-wl/build-wl.sh
modinfo /var/tmp/pwe-wlbuild/src/wl.ko
nm -u /var/tmp/pwe-wlbuild/src/wl.ko | grep -i firmware || echo "no external firmware symbols"
dpkg-deb -I /var/tmp/pwe-wlbuild/out/pve-broadcom-sta-wl_*.deb
dpkg-deb -c /var/tmp/pwe-wlbuild/out/pve-broadcom-sta-wl_*.deb
```

Observed: `vermagic: 7.0.14-30-pve SMP preempt mod_unload modversions`, `depends: cfg80211`, `alias: pci:v*d*sv*sd*bc02sc80i*`, `license: MIXED/Proprietary`, no `firmware:` lines, no `request_firmware`; build 2 warnings/0 errors; `.deb` `sh -n` clean and bit-reproducible. Synthetic live-tree injection gave `updates/dkms/wl.ko: kernel/net/wireless/cfg80211.ko`, `alias pci:v*d*sv*sd*bc02sc80i* wl`, and `modprobe -d <root> -S 7.0.14-30-pve --show-depends wl` printed cfg80211 then wl. Regulatory database signer is `CN=benh@debian.org`; `cfg80211.ko` contains `benh@debian.org` and `sforshee` trusted-key subjects.

### 9.2 Live installer environment

```bash
# module metadata and dependency resolution
modinfo /usr/lib/modules/7.0.14-30-pve/updates/dkms/wl.ko
grep '^updates/dkms/wl\.ko:' /usr/lib/modules/7.0.14-30-pve/modules.dep
# expect: updates/dkms/wl.ko: kernel/net/wireless/cfg80211.ko
grep 'pci:v\*d\*sv\*sd\*bc02sc80i\* wl$' /usr/lib/modules/7.0.14-30-pve/modules.alias
modprobe --show-depends wl
modprobe wl
lsmod | grep '^wl '
dmesg | grep -Ei 'wl|cfg80211|regulatory|firmware'
```

Expected observations:

- `modprobe --show-depends wl` prints `cfg80211.ko` then `wl.ko`; `lsmod` shows `wl` with `cfg80211` in use; kernel taint notices for out-of-tree/proprietary license are expected.
- `dmesg` must **not** contain `cfg80211: failed to load regulatory.db` or `cfg80211: loaded regulatory.db is malformed or signature is missing/invalid`; it should show regulatory.db loaded/signature verification. `wl` does not log external firmware requests (firmware embedded); anything like `direct firmware load ... failed` for `brcmfmac4360` indicates the wrong driver is binding.
- `lspci -nnk` shows `14e4:43a0` (subsystem `106b:013b`) with `Kernel driver in use: wl`; `lsmod` shows no `bcma`, `b43`, `brcmfmac`; blacklist file present at `/usr/lib/modprobe.d/pve-broadcom-sta-wl.conf`.

```bash
ip link
iw dev
ls -l /sys/class/net/*/wireless
rfkill list
iw dev wlan0 scan | sed -n '1,40p'          # expect BSS entries/SSIDs
# WPA2 association via existing stage
/usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh detect
/usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh scan --iface wlan0
/usr/share/proxmox-wifi/bin/pwe-wifi-stage.sh connect --iface wlan0 --ssid "<SSID>" --psk-stdin
# or directly:
wpa_supplicant -B -i wlan0 -c /run/proxmox-wifi/wpa_supplicant-wlan0.conf -D nl80211
wpa_cli -i wlan0 status                      # expect wpa_state=COMPLETED
ip addr show wlan0; ip route; cat /etc/resolv.conf
```

A WLAN interface under `/sys/class/net/*/wireless`, scan output, `wpa_state=COMPLETED`, a DHCP/static IPv4 address, default route and DNS resolution/ping prove firmware bring-up, scan and WPA2 association. Wrong-passphrase retry/fallback behavior is covered by `installer/wifi` and T5/T9/T10.

### 9.3 Installed target environment

During/after installation (host-side from the live installer or a recovery shell):

```bash
# from the live environment after extract_data (before/after unmount; adjust target mount):
ls -l /target/lib/modules/7.0.14-30-pve/updates/dkms/wl.ko
ls -l /target/etc/modprobe.d/pve-broadcom-sta-wl.conf \
      /target/etc/modules-load.d/pve-broadcom-sta-wl.conf \
      /target/lib/firmware/regulatory.db /target/lib/firmware/regulatory.db.p7s
chroot /target dpkg-query -W wpasupplicant iw rfkill wireless-regdb \
      libnl-genl-3-200 libpcsclite1 pve-broadcom-sta-wl
chroot /target modinfo -k 7.0.14-30-pve wl
chroot /target modprobe --show-depends wl
grep '^updates/dkms/wl\.ko:' /target/lib/modules/7.0.14-30-pve/modules.dep
readlink -f /target/lib/firmware/regulatory.db   # .../regulatory.db-debian
```

After the first reboot on the Mac mini:

```bash
uname -r                                      # 7.0.14-30-pve
lsmod | grep '^wl '; modinfo wl | grep -E '^(vermagic|depends|alias)'
dmesg | grep -Ei 'wl|cfg80211|regulatory|firmware'
lspci -nnk | grep -A3 -i '14e4:43a0'
ip link; iw dev; wpa_cli -i wlan0 status       # wpa_state=COMPLETED
ip addr show wlan0; ip route; resolvectl status 2>/dev/null || cat /etc/resolv.conf
curl -kI https://<host-ip>:8006/             # Proxmox web UI over Wi-Fi
lsmod | grep -E '^(bcma|b43|brcmfmac)' || echo "conflicting drivers not loaded"
```

Then test Ethernet fallback (plug cable/reboot, confirm wired management and no Wi-Fi regression) and security state: if UEFI Secure Boot is active, check `dmesg | grep -i lockdown` and confirm whether unsigned `wl.ko` was rejected; expected remediation is disable Secure Boot or sign/enroll a module key (T10).

## 10. Risks, limitations and open items

- **Hardware runtime unverified:** build/module metadata/dependency resolution are verified statically; actual `modprobe wl`, BCM4360 firmware bring-up, scan and WPA2 association on the Mac mini require T10 (or PCI passthrough T9). No claim of hardware success is made here.
- **Secure Boot:** unsigned `wl.ko` is rejected under Secure Boot lockdown (kernel `LOCK_DOWN_IN_SECURE_BOOT=y`, `MODULE_SIG_FORCE` unset). Verify Mac mini Secure Boot state; disable it or provision a signed module/MOK before testing.
- **Kernel updates:** prebuilt module is tied to `7.0.14-30-pve`; every kernel update needs a rebuild with matching headers, or kernel upgrades must be held on Wi-Fi-only nodes. `wl` runtime stability on kernel 7.0 remains a field-test risk; retain Ethernet fallback and rollback docs.
- **nl80211 vs wext:** driver advertises cfg80211 station/scan/connect ops and host-net emits `wpa-driver nl80211`; if hardware association fails, test legacy `wext` as a diagnostic fallback before changing templates.
- **Licensing:** Broadcom `wl`/embedded firmware are proprietary `non-free`; no compiled binary or ISO containing `wl.ko` may be published without explicit user approval/legal review (R4 in `docs/risk-register.md`). All build artifacts stay in ignored `/var/tmp` or `~/` scratch.
- **Environment anomaly observed in T3:** the T2 home-directory ISO copy `/home/conno/pwe-build/t2-iso/download/proxmox-ve_9.3-1.iso` had 5 bytes corrupted when first read in this session (SHA-256 changed); the read-only backup copy `/mnt/g/pwe-t2/proxmox-ve_9.3-1.iso` remained valid at `cc4fc97b…50bd36`. T3 re-verified and used a fresh copy from that backup; all hashes cited here match T2.

## 11. Verification artifacts and source references

- T3 evidence saved under `C:\Users\Connor\AppData\Local\Temp\helix-teamwork\0bc06ea9-7c6d-4ad2-bf74-d3a43b7f0d0c\t3-artifacts\` (build transcript, ISO/kernel/module/firmware inspection, package/dependency closure, regulatory signature, final checks).
- T2 ISO architecture facts: `docs/iso-architecture.md`.
- Risk register R4/R5/R8: `docs/risk-register.md`.
- Build scripts: `drivers/broadcom-wl/build-wl.sh`, `drivers/broadcom-wl/package-deb.sh`; live injection: `iso/inject-wl-installer.sh`; machine-readable manifest: `drivers/wifi-driver-manifest.json`.
- Prior research documents `docs/compatibility-audit.md` and `docs/kernel-driver-analysis.md` remain background references; this document and the manifest are authoritative for the restart T3 implementation.
