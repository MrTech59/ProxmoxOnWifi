# Proxmox Wi-Fi Edition — Proxmox VE 9.3 Compatibility Audit

**Date:** 2026-11-26
**Target:** Apple Mac mini (Late 2014), Macmini7,1 — Broadcom BCM4360
**Platform:** Proxmox VE 9.3-1 (Debian 13.8 Trixie)
**ISO audited:** `proxmox-ve_9.3-1.iso`, SHA-256 `cc4fc97b9ac3a5712ad5b665195753571923a18e11f5c2ebb113fdc29a50bd36` (1,808,074,752 bytes)

---

## 1. Executive summary

The Mac mini Late 2014's wireless card is a **Broadcom BCM4360** (PCI `14e4:43a0`, rev 03, Apple subsystem `106b:013b`). This is a difficult chipset for Linux: the open-source drivers do **not** support it, and the only working driver is Broadcom's proprietary `wl` (package `broadcom-sta-dkms`, Debian `non-free`).

The good news: `wl` **explicitly supports BCM4360** and the PVE 9.3 kernel is a standard mainline-derived 7.0 kernel, for which working `wl` build patches now exist. The bad news: the driver is fragile — every recent kernel release has broken its build, Debian's packaged version predates the kernel 7.0 fix, and the PVE ISO ships **no wireless userspace at all** (no `iw`, `wpa_supplicant`, `iwd`, or `rfkill`) and **no kernel headers**, so Wi-Fi cannot work during installation without modifying the ISO.

**Verdict: CONDITIONAL YES** — see §7.

## 2. Verified facts vs. assumptions

### Confirmed by direct inspection of the ISO (2026-11-26)

| Fact | Evidence |
|---|---|
| PVE 9.3 = Debian 13.8 Trixie, kernel 7.0 default, kernel 7.3 opt-in, QEMU 11.1, LXC 7.0 | `Release.txt` on ISO |
| Default kernel package: `proxmox-kernel-7.0.14-30-pve-signed` | `proxmox/packages/Packages`, `/boot/linux26`, squashfs `/boot/vmlinuz-7.0.14-30-pve` |
| Kernel config has `CFG80211=m`, `MAC80211=m`, `RFKILL=y`, `BRCMFMAC=m`, `B43=m`, `BCMA=m`, `SSB=m` | `pve-installer.squashfs:/boot/config-7.0.14-30-pve` |
| No `wl`/proprietary-Broadcom kernel config option exists (out-of-tree driver) | same config |
| All relevant in-tree wireless modules (`brcmfmac.ko`, `brcmfmac-bca/cyw/wcc`, `brcmsmac.ko`, `brcmutil.ko`, `b43.ko`, `b43legacy.ko`, `bcma.ko`, `ssb.ko`, `cfg80211.ko`, `mac80211.ko`, `rfkill.ko`) are present in the installer squashfs | `unsquashfs -l pve-installer.squashfs` under `/usr/lib/modules/7.0.14-30-pve/` |
| Firmware set is linux-firmware-based; **no `brcmfmac4360`/`brcmfmac43600` firmware present** (irrelevant for `wl`, which embeds its own) | `/usr/lib/firmware/brcm/` listing |
| ISO package set (554 .debs in `proxmox/packages`) contains **no** `broadcom-sta*`, `wpasupplicant`, `iw`, `wireless-tools`, `rfkill`, `iwd`, `hostapd`, `network-manager`, `dkms`, `linux-headers`, or `proxmox-headers-*` | grep of `Packages` index |
| Installer boot script `unconfigured.sh` runs `dhclient` on all links, sets up optional `proxmox-vlan=`, and only calls `handle_wireless()` when `proxdebug` is set — and even then only if `/usr/libexec/iwd` exists, which it does not | extracted `usr/sbin/unconfigured.sh` |
| Installer GUI `proxinstall` (Perl + Gtk3 + WebKit2) flow: intro → hdsel → country → password → **ipconf (static CIDR/gateway/DNS only)** → ack → extract | extracted `usr/bin/proxinstall`, `ipconf.htm` |
| Management NIC list comes from `Proxmox::Sys::Net::query_netdevs()` (`ip -details -json address show`); "physical" = link_type `ether` with no `info_kind` — a wlan interface would appear, but there is no way to associate it | extracted `Proxmox/Sys/Net.pm` |
| Generated target config is ifupdown2 (`/etc/network/interfaces` via `generate_ifupdown2_config()`) plus bond/VLAN support | `Proxmox/Install.pm` |
| Installed-system Debian sources enable `main contrib non-free-firmware` — **not `non-free`**, where `broadcom-sta-dkms` lives | `pve-base.squashfs:/etc/apt/sources.list.d/debian.sources` |
| Kernel has `CONFIG_MODULE_SIG=y` but **not** `CONFIG_MODULE_SIG_FORCE` — unsigned DKMS modules load (Secure Boot would still reject them) | kernel config |

### Confirmed by external sources

| Fact | Source |
|---|---|
| Macmini7,1 Wi-Fi = BCM4360 `14e4:43a0` rev 03, subsystem `106b:013b`; Ethernet = BCM57766 `14e4:1686` | InsanelyMac lspci dump; doesitomarchy.com component DB |
| `wl` (broadcom-sta) supports BCM4360 — modalias `pci:v000014E4d000043A0sv*` in Debian package metadata | AppStream Debian metadata |
| `b43` cannot drive BCM4360 rev 03: `FOUND UNSUPPORTED PHY (Analog 12, Type 11 (AC), Revision 1)` | rgardam/mbp2013-ubuntu-broadcom README |
| `brcmfmac` does not support BCM4360 (its PCIe table lists 43602 `43ba`, 4365, 4366… but not `43a0`) and linux-firmware ships no 4360 image | kernel.org wireless docs; linux-firmware tree |
| `broadcom-sta-dkms` is in Debian **non-free**: trixie `6.30.223.271-26`, trixie-backports `-29~bpo13+2`, sid `-32` | sources.debian.org |
| wl fails to build on kernels ≥ 6.15 without patches; 6.17 needed EXTRA_CFLAGS/timer/cfg80211 fixes; **kernel 7.0 needed an additional fix** (`44-build-dirty-fix-for-the-linking.patch`, Ubuntu `6.30.223.271-23ubuntu1.3`, LP#2161038, released 2026-09-02, verified on `7.0.0-30-generic`) | Ubuntu changelog, Launchpad bug 2161038, Jamie Ede blog |
| Debian bug #1106546: `-26`/`-27` fail to build on kernel 6.15; 6.12 had load-time warnings/crashes (bugs #1099014, #1100832) | bugs.debian.org |
| PVE kernel headers are separate packages: `proxmox-default-headers` → `proxmox-headers-X.Y`, fetched from PVE apt repos **after** install | Proxmox forum, pve-kernel repo docs |
| `bcm4360` (xZinio/bcm4360): third-party DKMS driver, GPLv2 wrapper + Broadcom microcode blobs extracted at install; `bcm4360` (wl-derived) and `bcm4360_open` (no Broadcom code); tested on kernel 7.2, Arch, MacBookAir7,2 | github.com/xZinio/bcm4360 |
| ifupdown/ifupdown2 can drive Wi-Fi via `wpa-ssid`/`wpa-psk`/`wpa-driver` options handled by `wpasupplicant` hooks | Debian handbook, wpasupplicant README.Debian |

### Assumptions / unverified

- Whether Debian's `broadcom-sta` `-29` (trixie-backports, uploaded 2026-06) or `-32` (sid, 2026-08) contains the kernel-7.0 build fix. The 7.0 fix landed upstream ~2026-08-19; `-32` may include it, `-29` almost certainly does not. **Must be verified by an actual DKMS build against `proxmox-headers-7.0`.**
- Whether `wl` built against Ubuntu's `7.0.0-30` kernel config also builds against `proxmox-kernel-7.0.14-30-pve` (PVE kernels carry extra patches, ZFS built-in, different config). High probability of success but unproven.
- Runtime stability of `wl` on kernel 7.0 beyond "it builds and associates" — historical crash bugs on 6.12 are concerning.
- Whether Macmini7,1 needs any Apple-specific firmware/NVRAM quirks under `wl` (none documented; other Macs work).

## 3. Hardware compatibility (WP1)

| Item | Value |
|---|---|
| Model | Mac mini (Late 2014), Macmini7,1 |
| Wi-Fi chipset | Broadcom BCM4360 802.11ac Dual Band, PCI `14e4:43a0` rev `03` |
| Subsystem | Apple `106b:013b` |
| Wired NIC | Broadcom BCM57766 `14e4:1686` (`tg3` driver, in-tree, works) |
| Working Linux driver | **`wl` only** (proprietary, `broadcom-sta-dkms`) |
| Non-working drivers | `b43` (unsupported AC PHY rev 1), `brcmfmac` (chip not in table, no firmware) |

The `bcma-pci-bridge` binds to the device and creates the PCI function, but no MAC80211 device results — matches the Rocky Linux 9.5 field report for the same machine.

## 4. Proxmox kernel compatibility (WP2)

- Default kernel: **`proxmox-kernel-7.0.14-30-pve`** (signed variant on ISO). Opt-in 7.3 series exists per release notes but is not on the ISO.
- Wireless stack is fully modular: `cfg80211`, `mac80211`, `rfkill` and all in-tree Broadcom drivers are `=m` and shipped in the installer squashfs — but they cannot drive this chip.
- `wl` is out-of-tree; it builds via DKMS against `proxmox-headers-7.0` (or the exact `proxmox-headers-7.0.14-30`), which is **not on the ISO** — must come from the PVE apt repository post-install.
- Module signing is enabled but not enforced (`CONFIG_MODULE_SIG_FORCE` unset), so DKMS output loads; under Secure Boot an enrolled MOK/shim flow would be needed (PVE supports secure boot via `proxmox-secure-boot-support`).
- Kernel 7.0 API breakage for `wl` is **known and patched upstream** in the packaging ecosystem (see §2), but the exact Debian package carrying the fix for trixie must be confirmed at implementation time.

## 5. Installer integration findings (WP3)

The PVE installer is **wired-only by design**:

- `unconfigured.sh` brings up links with `dhclient` (10 s timeout) and proceeds regardless; a Wi-Fi-only machine would simply have no management network in the live environment.
- A dormant `handle_wireless()` exists but is gated behind `proxdebug` **and** requires `iwd`, which is absent from the squashfs — it cannot work today.
- The GUI/TUI/auto installers all consume the same `run-env` JSON (`query_netdevs`); a `wlan*` interface would be listed (it reports link_type `ether`), but there is no SSID/password step anywhere, and `ipconf` writes a static ifupdown2 config for a chosen NIC.
- VLAN-on-live (`proxmox-vlan=`) and DHCP options for auto-install exist and are interface-agnostic — reusable hooks.

Making Wi-Fi work *during* installation requires: adding `wl.ko` (or building it in-env, which needs headers — absent), a supplicant (`iwd` or `wpa_supplicant`), `iw`/`rfkill`, firmware if needed, and UI changes in `proxinstall`/TUI/auto-installer answer schema. All are feasible squashfs modifications, but they are non-trivial and must be rebuilt per kernel.

## 6. Installed-system persistence (WP4 preview)

Viable path (details in `installer-integration-design.md`):

1. Post-install: enable `non-free` in `debian.sources`, `apt install broadcom-sta-dkms wpasupplicant` (+ `proxmox-default-headers` if not pulled).
2. Configure `/etc/network/interfaces` stanza with `wpa-ssid`/`wpa-psk` (chmod 600) — survives reboots via ifupdown2.
3. DKMS rebuilds `wl` automatically on kernel updates — provided the packaged version builds on 7.x; otherwise pin/patch.
4. Ethernet fallback preserved; Wi-Fi failure does not block boot (ifupdown `allow-hotplug` semantics).

## 7. Verdict

| Question | Answer |
|---|---|
| Is BCM4360 support possible on PVE 9.3? | **CONDITIONAL YES** — via proprietary `wl`/DKMS |
| Does the default PVE 9.3 kernel (7.0.14-30-pve) work with `wl`? | **LIKELY, UNVERIFIED** — kernel-7.0 build fix exists upstream (Aug 2026); must be confirmed with an actual DKMS build against `proxmox-headers-7.0` |
| Can Wi-Fi work during installation? | **NO today; YES with ISO modification** — requires adding driver, supplicant, tools, and installer UI changes |
| Can Wi-Fi persist after installation? | **YES, with caveats** — DKMS + ifupdown2/wpa_supplicant path is standard; fragility across kernel updates is the main risk |
| Redistribution in a custom ISO? | **Legally risky / not recommended** — `wl` is non-free proprietary; Debian's archive distribution terms do not automatically extend to a third-party ISO. See `risk-register.md` |

## 8. Sources

All URLs accessed 2026-11-26.

- InsanelyMac lspci dump (Macmini7,1): https://www.insanelymac.com/forum/topic/318102-lspci-and-codec-dumps-of-mac-mini-71/
- doesitomarchy component DB (BCM4360 → Macmini7,1, `14e4:43a0`, drivers bcma-pci-bridge/wl): https://doesitomarchy.com/components
- Rocky Linux forum field report (same hardware, `bcma-pci-bridge` bound, no wlan): https://forums.rockylinux.org/t/nmtui-radio-wi-fi-hardware-missing/18103
- kernel.org brcm80211 driver docs (supported-chip table): https://wireless.docs.kernel.org/en/latest/en/users/drivers/brcm80211.html
- ArchWiki Broadcom wireless: https://wiki.archlinux.org/title/Broadcom_wireless
- Debian sources — broadcom-sta versions: https://sources.debian.org/patches/broadcom-sta/ and https://sources.debian.org/src/broadcom-sta/
- Debian AppStream metadata (modalias incl. `43a0`): https://appstream.debian.org/trixie/non-free/metainfo/broadcom-sta-dkms.html
- Debian bugs: #1099014, #1100832, #1106546 — https://bugs.debian.org/cgi-bin/pkgreport.cgi?pkg=broadcom-sta-dkms
- Ubuntu Launchpad broadcom-sta changelog (6.15/6.16/6.17/7.0 fixes): https://launchpad.net/ubuntu/+source/broadcom-sta/+changelog
- LP#2161038 kernel-7.0 fix: https://bugs.launchpad.net/ubuntu/+source/broadcom-sta/+bug/2161038
- Jamie Ede — patching wl for 6.17: https://jamieede.com/posts/broadcom-sta-wl-driver-kernel-6-17/
- rgardam/mbp2013-ubuntu-broadcom (b43 unsupported-PHY evidence, 6.17 patch set): https://github.com/rgardam/mbp2013-ubuntu-broadcom
- Nurozen/broadcom-sta-6.17 (patched wl source): https://github.com/Nurozen/broadcom-sta-6.17
- xZinio/bcm4360 (alternative DKMS driver): https://github.com/xZinio/bcm4360
- antoineco/broadcom-wl issue #13 (brcmfmac does not support BCM4360): https://github.com/antoineco/broadcom-wl/issues/13
- Proxmox forum — kernel headers packages: https://forum.proxmox.com/threads/correct-way-to-install-proxmox-kernel-headers-and-related-support-files.174898/
- pve-kernel repo docs: https://github.com/proxmox/pve-kernel
- Debian Handbook §8.2.2 + wpasupplicant README.Debian (ifupdown wireless): https://debian-handbook.info/browse/stable/sect.network-config.html
- Proxmox VE 9.3 release notes (on ISO `Release.txt`)
