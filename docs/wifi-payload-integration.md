# Wi-Fi Payload Integration — Live Installer and Installed Target (T4 / Milestone 3)

**Date:** 2026-12-17
**Scope:** Proxmox VE 9.3-1 (`proxmox-ve_9.3-1.iso`, SHA-256 `cc4fc97b…50bd36`), kernel `7.0.14-30-pve`
**Consumes:** [`drivers/wifi-driver-manifest.json`](../drivers/wifi-driver-manifest.json) (T3, manifest SHA-256 `83bddec1371a6b24661064d15e205295c916ec7403e7def7188983ad08624fd2` at commit `57a7d65`) and [`docs/wifi-driver.md`](wifi-driver.md)
**Verified environment:** WSL2 Debian 13.5 (trixie), jq 1.7, xorriso 1.5.6, squashfs-tools 4.6.1, kmod 34.2, OpenSSL 3.5.6, binutils 2.44
**Status:** Payload build, live `pve-installer.squashfs` injection, target package pool injection, installed-system hook and both-environment verification are implemented and exercised on extracted/staged official payloads. The full hybrid BIOS+UEFI ISO repack entry point is implemented by T8 (`build/build-wifi-iso.sh`, `docs/iso-build.md`); QEMU/BIOS/UEFI install testing is T9; physical Macmini7,1 load/scan/WPA2 testing is T10. No hardware success is claimed here.

## 1. What T4 adds and what it deliberately does not change

| Layer | Added/modified | Notes |
|---|---|---|
| Live installer overlay (`pve-installer.squashfs`) | `wl.ko` + blacklist + depmod metadata, six Wi-Fi tools, five shared libraries, regulatory DB + symlinks, target-apply hook + generated env; T8 adds the minimal live-boot DHCP fix to `unconfigured.sh` | Copied from pinned packages; official files replaced/modified only by the minimal `Install.pm` hook, the T5 `proxinstall` patch and the T8 `unconfigured.sh` pre-GUI DHCP patch |
| Live initramfs (`/boot/initrd.img`) | **Unchanged** | Manifest `deployment.initramfs.required=false`; `wl` loads after `switch_root` from the overlay. Verification rejects a partial initramfs wireless injection |
| Installer core (`Proxmox/Install.pm`) | One hook call after package configure in `extract_data()` | Makes all frontends (GUI, TUI, auto) run the installed-system payload hook while `/target` is mounted |
| Target package pool (`/proxmox/packages`) | Seven pinned `.deb` files + seven `Packages` stanzas | `extract_data()` installs the pool with `dpkg --force-depends --no-triggers`; the mirror under `dists/trixie` is intentionally untouched (not configured in target apt sources) |
| Installed target | `wl.ko`, `/etc/modprobe.d/pve-broadcom-sta-wl.conf`, `/etc/modules-load.d/pve-broadcom-sta-wl.conf`, `wireless-regdb` files via alternatives, tools/libs, wpasupplicant ifupdown hooks | `pve-broadcom-sta-wl` postinst runs `depmod`; `wireless-regdb` postinst registers `update-alternatives`; the T4 hook verifies/repairs missing owned files and itself never touches network configuration. The T6 extension of this hook delegates selected Wi-Fi persistence to `host-net` when `/run/proxmox-wifi/result.env` exists (`docs/wifi-host-networking.md`). |
| Boot chain / signed shim / GRUB / kernel / `/boot/initrd.img` | **Unchanged** | Out of scope for T4; T8's `build/build-wifi-iso.sh` repacks with T2's xorriso/squashfs parameters |

Licensing (`docs/wifi-driver.md` §8): `pve-broadcom-sta-wl` contains proprietary Broadcom `wl` code and embedded firmware. It is built locally, kept in ignored scratch and **must not be committed or published** without legal review; the hook, scripts, manifest, docs and redistributable Debian packages contain no Broadcom binary.

## 2. Scripts added

| Script | Purpose |
|---|---|
| `iso/lib/wifi-payload-common.sh` | Manifest loading/mandatory-field validation, pinned file checks, root-aware symlink resolution, canonical blacklist/modules-load content, regulatory pin parsing |
| `iso/build-wifi-payload.sh` | Builds a reproducible payload tree from the T3 manifest: verifies kernel headers config, reuses/builds pinned `wl.ko` + local `.deb` via `drivers/broadcom-wl/build-wl.sh`, downloads and verifies the seven packages, stages live files + hook + generated env + `Packages.stanzas` + `SHA256SUMS` |
| `iso/inject-wifi-live.sh` | Idempotently injects the payload into an extracted `pve-installer.squashfs` tree via `inject-wl-installer.sh`, copies live files/symlinks, applies the `Install.pm` hook patch, applies the T8 live-boot DHCP fix (`inject-live-dhcp.sh`), then injects T5-T7 and runs fail-closed verification |
| `iso/inject-live-dhcp.sh` | T8 (T9 F5) idempotent, fail-closed patch of `usr/sbin/unconfigured.sh`: pins stock SHA-256 `51ad3394…5019`, restricts the pre-GUI `dhclient -v` probe to wired Ethernet links (requested VLAN links preserved), bounds it with `timeout 30`, makes failure non-fatal so Wi-Fi-only hosts reach the installer GUI |
| `iso/patches/unconfigured-live-dhcp.patch` | Minimal unified diff for `usr/sbin/unconfigured.sh` implementing the wired-only/bounded/non-fatal DHCP probe |
| `iso/inject-wifi-target-pool.sh` | Idempotently copies the seven `.deb`s into `<iso-tree>/proxmox/packages` and updates `Packages` atomically (preserves existing stanzas; fails closed on conflicting version/SHA) |
| `iso/payload/pwe-wifi-payload-apply.sh` | Installed-system hook staged into the live overlay; verifies/installs target module, blacklist, autoload rule, regulatory DB links, tools/libs and depmod metadata; fails closed on conflict/missing cfg80211/missing packages. T6 adds a final step: when `<wifi-state-dir>/result.env` exists it invokes the injected `host-net/bin/pwe-host-net-apply.sh`; without a result (Ethernet fallback) network configuration is untouched |
| `iso/patches/install-pm-wifi-payload-hook.patch` | Minimal unified diff against `usr/share/perl5/Proxmox/Install.pm` calling the hook after `dpkg --force-confold --configure -a` |
| `iso/verify-wifi-payload.sh` | Independent pass/fail verifier with `--payload`, `--installer-root`, `--live-root`, `--target-root`, `--initrd-root`, `--iso-tree`; exits non-zero on any FAIL |
| `iso/tests/test-wifi-payload.sh` | Self-contained component test (stub tools, synthetic target root): hook install/idempotency/repair/conflict/kernel-missing/driver-missing/package registration and entry-point failure behavior; wired into `tests/run-component-tests.sh` |
| `iso/tests/test-unconfigured-dhcp.sh` | T8 tests for the live-boot DHCP fix: patch application to stock context, fail-closed/idempotent injection, and functional tests of the patched block with fake sysfs/mock tools (42 checks; wired into `tests/run-component-tests.sh`) |

## 3. Payload inputs read from the T3 manifest

`iso/build-wifi-payload.sh` fails before modifying any output if any of these is missing or mismatched:

- Kernel release `7.0.14-30-pve`, arch `amd64`; headers package `proxmox-headers-7.0.14-30-pve_7.0.14-30_amd64.deb` SHA-256 `1ef90c57…f7238` extracted `.config` checked against all 29 `CONFIG_*` values in the manifest (`CFG80211=m`, `CFG80211_REQUIRE_SIGNED_REGDB=y`, `CFG80211_USE_KERNEL_REGDB_KEYS=y`, `RFKILL=y`, `MODULE_SIG_FORCE` unset, lockdown options).
- `wl.ko` SHA-256 `e7399b7a0230c141baa270468202e101078258ffae027c14af28cabe1ad068b0`, 9,941,312 bytes; `pve-broadcom-sta-wl_6.30.223.271-30~bpo13+1+pwe1_amd64.deb` SHA-256 `52fab5f6…a993`, 1,958,864 bytes. If absent/mismatched, the script invokes `drivers/broadcom-wl/build-wl.sh` with `WORK=/var/tmp/pwe-wlbuild` and re-verifies exact manifest pins (override `--driver-work` is available but breaks the pinned hash by design).
- Seven target packages in `packages.target_pool_add` (version, architecture, filename, SHA-256, size and `dpkg-deb` control fields all checked): `pve-broadcom-sta-wl`, `wpasupplicant 2:2.10-24+deb13u2`, `iw 6.9-1`, `rfkill 2.41.5-0+deb13u1`, `wireless-regdb 2026.09.03-1~deb13u1`, `libnl-genl-3-200 3.7.0-2`, `libpcsclite1 2.3.3-1`.
- Live files are staged from extracted pinned packages using the manifest's `userspace.installer_live_required_files` and `firmware.regulatory_database.installer_live_layout` lists. `libnl-3-200` and `libnl-route-3-200` are already in the official pool (`packages.target_pool_already_present`), so their `.deb`s are sourced from the official pool directory (`--iso-tree` or `--pool-dir`) and verified against manifest hashes; they are not added to `/proxmox/packages`.
- Regulatory files checked against manifest pins: `regulatory.db-debian` (6,348 bytes, SHA-256 `7e236caecd939c8ec98be4870bf30422f28ffef2565a38aaaa2d9ddabd0c2641`) and `regulatory.db.p7s-debian` (1,118 bytes, SHA-256 `a99178473a425a1e14cf821f18f9aef4c8f2a6582dfdc1d89b31e87b924765e1`). The driver embeds its firmware (`wl.ko` has no `firmware:` entries and no `request_firmware` symbol); no BCM4360 firmware file is copied.

## 4. Live installer modifications (exact)

`iso/inject-wifi-live.sh <installer-root> <payload-dir>` writes into the extracted `pve-installer.squashfs` tree (mode/owner preserved):

```text
usr/lib/modules/7.0.14-30-pve/updates/dkms/wl.ko
usr/lib/modprobe.d/pve-broadcom-sta-wl.conf
usr/lib/modules/7.0.14-30-pve/modules.{dep,alias,symbols,...}   (depmod regenerated)
usr/sbin/wpa_supplicant
usr/sbin/wpa_cli
usr/sbin/wpa_action
usr/bin/wpa_passphrase
usr/sbin/iw
usr/sbin/rfkill
usr/lib/x86_64-linux-gnu/libnl-3.so.200 -> libnl-3.so.200.26.0
usr/lib/x86_64-linux-gnu/libnl-3.so.200.26.0
usr/lib/x86_64-linux-gnu/libnl-genl-3.so.200 -> libnl-genl-3.so.200.26.0
usr/lib/x86_64-linux-gnu/libnl-genl-3.so.200.26.0
usr/lib/x86_64-linux-gnu/libnl-route-3.so.200 -> libnl-route-3.so.200.26.0
usr/lib/x86_64-linux-gnu/libnl-route-3.so.200.26.0
usr/lib/x86_64-linux-gnu/libpcsclite.so.1
usr/lib/x86_64-linux-gnu/libpcsclite_real.so.1
usr/lib/firmware/regulatory.db-debian
usr/lib/firmware/regulatory.db.p7s-debian
usr/lib/firmware/regulatory.db -> regulatory.db-debian
usr/lib/firmware/regulatory.db.p7s -> regulatory.db.p7s-debian
etc/libnl-3/classid
etc/libnl-3/pktloc
usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh   (0755)
usr/share/proxmox-wifi/share/pwe-wifi-payload.env       (0644, generated)
usr/share/perl5/Proxmox/Install.pm                       (minimal hook patch)
usr/sbin/unconfigured.sh                                 (T8 live-boot pre-GUI DHCP fix)
```

- `iso/inject-wl-installer.sh` validates `wl.ko` vermagic/depends/modalias, writes module + blacklist, runs `depmod -b`, and requires `updates/dkms/wl.ko: kernel/net/wireless/cfg80211.ko` and `alias pci:v*d*sv*sd*bc02sc80i* wl` in `modules.alias`.
- Blacklist (identical to the package and live file): `b43 b43legacy b44 bcma brcm80211 brcmsmac brcmfmac brcmutil ssb`; `tg3` Ethernet is not blacklisted.
- `Install.pm` patch inserts after `dpkg --force-confold --configure -a` in `extract_data()`:

```perl
        my $wifi_payload_hook = '/usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh';
        if (-x $wifi_payload_hook) {
            syscmd([$wifi_payload_hook, '--target-root', $targetdir]) == 0
                || die "proxmox-wifi: target payload apply failed\n";
        }
```

  This runs while `/target` is still mounted (before diversion removal, initramfs regeneration and unmount). Failure aborts the install rather than silently producing a target without Wi-Fi support. Re-running injection detects the marker and does not patch twice.
- T8 live-boot DHCP fix (`iso/inject-live-dhcp.sh`, T9 F5): the stock live PID 1 runs `dhclient -v` on every interface before the installer GUI. ISC dhclient exits 1 on non-Ethernet devices (e.g. the mac80211_hwsim monitor interface, device type 803) and retries indefinitely on unassociated wireless interfaces, aborting/stalling Wi-Fi-only boots before the GUI. The patch adds `setup_live_wired_links()` (ARPHRD_ETHER interfaces without `/sys/class/net/<dev>/wireless` or `phy80211`; explicit `live_vlan_links` from `proxmox-vlan=` are still used unchanged), invokes `timeout 30 dhclient -v $live_wired_links || echo "DHCP failed or timed out ($?), continuing."`, and skips DHCP cleanly when no wired interface exists. Injection pins stock SHA-256 `51ad3394923ef5567ccc0a021f3b3c363e123339ca648a8a131154a6723d5019`, patches via a temp file with mode/owner preserved, verifies markers/`bash -n`, expects the marker `# PWE-WIFI-LIVE-DHCP-V1` exactly once, and rejects non-stock/partial/duplicate content without modifying the tree. Nothing else in `unconfigured.sh` is changed.
- `pwe-wifi-payload.env` is generated deterministically from the manifest: KVER/KREL, wl.ko SHA-256/size, blacklist/modules-load arrays, regulatory link mappings, required target files and their hashes/sizes, target package names/versions/files, hook path and manifest SHA-256. The hook never needs jq/python inside the live environment.
- Initramfs: no files are added. `verify-wifi-payload.sh --initrd-root` confirms the manifest policy and that the official initrd has no `wl.ko`/`cfg80211.ko`; a partial injection (wl without cfg80211/regulatory.db) is rejected.

## 5. Target package pool and installed-system hook

`iso/inject-wifi-target-pool.sh <iso-tree> <payload-dir>` copies the seven `.deb`s into `<iso-tree>/proxmox/packages/` (existing identical files preserved; conflicts fail) and updates `Packages` via an atomic Perl rewrite:

- Existing stanzas are kept byte-for-byte; an existing stanza for one of the seven packages is preserved if identical, or replaced only if version and SHA256 match; a conflicting version/SHA256 aborts.
- New stanzas include `Filename: ./<file>`, `Size`, `MD5sum`, `SHA1`, `SHA256`; `Packages` grows from 554 to 561 entries.
- `dists/trixie` is intentionally not modified: the installed target's apt sources do not reference it and `extract_data()` ignores it; T8 leaves it unchanged.

At install time, `extract_data()` installs every `/proxmox/packages/*.deb` (no apt resolution; the T3 dependency closure is satisfied by base + existing pool + the seven packages). Then the `Install.pm` hook runs `pwe-wifi-payload-apply.sh --target-root /target`, which:

1. Requires `/target/lib/modules/7.0.14-30-pve/kernel/net/wireless/cfg80211.ko` (wrong kernel or missing cfg80211 fails closed).
2. Installs `wl.ko` at `/lib/modules/7.0.14-30-pve/updates/dkms/wl.ko` if missing; checks SHA-256/size/modinfo (vermagic, `depends: cfg80211`, Broadcom alias). Existing correct files are preserved; differing files are not overwritten.
3. Ensures `/etc/modprobe.d/pve-broadcom-sta-wl.conf` (canonical blacklist) and `/etc/modules-load.d/pve-broadcom-sta-wl.conf` (`wl`); identical content is preserved, conflicting content fails closed.
4. Ensures `regulatory.db-debian`/`regulatory.db.p7s-debian` under `/usr/lib/firmware` and `/lib/firmware/regulatory.db{,.p7s}` resolving to the Debian-signed variant with pinned hashes. The package's `update-alternatives` chain (`/lib/firmware/regulatory.db -> /etc/alternatives/regulatory.db -> /lib/firmware/regulatory.db-debian`) is accepted unchanged; a missing link is created relative to the `-debian` file.
5. Installs missing Wi-Fi tools/shared libraries listed in the generated env from the live overlay/payload; verifies existing content by SHA-256 and symlink target.
6. With the default (no flag), requires all seven packages to be registered in `/target/var/lib/dpkg/status` as `install ok installed` at the exact manifest versions. `--allow-missing-packages` is only for file-level recovery/tests.
7. Runs `depmod -b /target 7.0.14-30-pve` and requires `modules.dep` (`updates/dkms/wl.ko: … cfg80211.ko`), `modules.alias` (`alias pci:v*d*sv*sd*bc02sc80i* wl`), and `modprobe -d /target -S 7.0.14-30-pve --show-depends wl` to resolve `cfg80211.ko` then `wl.ko`.
8. **T4 hook itself never reads/writes** `/etc/network/interfaces`, `/etc/network/interfaces.d/*`, `/etc/resolv.conf` or systemd networking units. T4's test fixture therefore verifies those files stay untouched when no Wi-Fi result exists. T6 adds step 9:
9. If `<wifi-state-dir>/result.env` exists (default `/run/proxmox-wifi/result.env`, written only by the T5 GUI Wi-Fi stage), preflights and invokes `/usr/share/proxmox-wifi/host-net/bin/pwe-host-net-apply.sh --target-root <targetdir> --state-dir <dir>` (injected by `iso/inject-hostnet-live.sh`), then `/usr/share/proxmox-wifi/guest-net/bin/pwe-guest-net-apply.sh --target-root <targetdir> --dhcp` (injected by `iso/inject-guestnet-live.sh`, T7; `--guestnet-no-dhcp` for static-only). The host-net apply validates and renders everything first and fails closed; its outputs are the mode-0600 `interfaces.d/zz-proxmox-wifi`, the targeted Wi-Fi/bridge rewrite of `/etc/network/interfaces`, `.link`/stock-pin reconciliation, DNS, recovery/verify systemd units and runtime tools (`docs/wifi-host-networking.md`). The guest-net apply then writes the routed `vmbr100` drop-in (`bridge-ports none`), `ip_forward`, deterministic `/etc/pve-wifi/guest.env`, dedicated dnsmasq DHCP config/unit, `proxmox-wifi-guestnat.service` and runtime NAT payload (`docs/wifi-guest-networking.md`). With no result, the hook logs and leaves networking untouched. Missing host-net or guest-net hook with an existing result aborts the install before any network write.

Installed layout after a stock install with this payload: `/lib/modules/7.0.14-30-pve/updates/dkms/wl.ko`, `/etc/modprobe.d/pve-broadcom-sta-wl.conf`, `/etc/modules-load.d/pve-broadcom-sta-wl.conf`, `/lib/firmware/regulatory.db{,.p7s}` -> Debian variant, `/usr/sbin/{iw,rfkill,wpa_supplicant,wpa_cli,wpa_action}`, `/usr/bin/wpa_passphrase`, `/usr/lib/x86_64-linux-gnu/{libnl-*,libpcsclite*}`, wpasupplicant's `/etc/wpa_supplicant/*.sh` and `/etc/network/if-*.d/wpasupplicant` symlinks, and `/usr/share/doc/pve-broadcom-sta-wl/copyright` (full Broadcom agreement).

## 6. Exact build and verification commands

Prerequisites: verified Debian 13.5 build environment (`sudo ./build/bootstrap-build-env.sh && ./build/check-build-env.sh`), verified official ISO, and an extracted ISO tree or at least the official `proxmox/packages` directory for the two already-present libnl packages.

```bash
# 1. Verify the official ISO and extract the package pool (outside the repo)
ISO=/mnt/g/pwe-t2/proxmox-ve_9.3-1.iso
echo "cc4fc97b9ac3a5712ad5b665195753571923a18e11f5c2ebb113fdc29a50bd36  $ISO" | sha256sum -c -
WORK=/var/tmp/pwe-t4            # ignored scratch, not in the repository
ISO_TREE=$WORK/iso-tree
mkdir -p "$ISO_TREE"
xorriso -osirrox on -indev "$ISO" \
    -extract /proxmox/packages "$ISO_TREE/proxmox/packages"

# 2. Build the pinned payload from the T3 manifest
cd /mnt/g/Dev/ProxmoxWifiEdition
bash iso/build-wifi-payload.sh --iso-tree "$ISO_TREE"
# Outputs: /var/tmp/pwe-wifi-payload/payload/{wl.ko,debs/,live-files/,Packages.stanzas,packages.tsv,payload-files.tsv,SHA256SUMS}

# 3. Extract the official squashfs payloads and inject the live installer tree
xorriso -osirrox on -indev "$ISO" \
    -extract /pve-installer.squashfs "$WORK/pve-installer.squashfs" \
    -extract /pve-base.squashfs "$WORK/pve-base.squashfs" \
    -extract /boot/initrd.img "$WORK/initrd.img"
unsquashfs -no-progress -d "$WORK/installer-sqfs" "$WORK/pve-installer.squashfs"
unsquashfs -no-progress -d "$WORK/base-sqfs" "$WORK/pve-base.squashfs"
mkdir -p "$WORK/initrd-root"
(cd "$WORK/initrd-root" && zstd -dc "$WORK/initrd.img" | cpio -idm --no-absolute-filenames)
sudo bash iso/inject-wifi-live.sh "$WORK/installer-sqfs" /var/tmp/pwe-wifi-payload/payload
#   T4 payload + Install.pm hook + T8 live-boot DHCP fix (unconfigured.sh)
#   + T5 stage + T6 host-net + T7 guest-net injection, then verify.
#   The payload must be rebuilt from current sources so its hook contains the T6 call.

# 4. Add the seven target packages to the ISO package pool and Packages index
bash iso/inject-wifi-target-pool.sh "$ISO_TREE" /var/tmp/pwe-wifi-payload/payload

# 5. Verify each environment (any combination; exit non-zero on FAIL)
bash iso/verify-wifi-payload.sh \
    --payload /var/tmp/pwe-wifi-payload/payload \
    --installer-root "$WORK/installer-sqfs" \
    --target-root "$WORK/target-root" \
    --initrd-root "$WORK/initrd-root" \
    --iso-tree "$ISO_TREE"

# Live overlay = pve-base + injected pve-installer (read-only overlayfs example)
mkdir -p "$WORK/live-{upper,work,merged}"
sudo mount -t overlay overlay \
    -o lowerdir="$WORK/installer-sqfs:$WORK/base-sqfs",upperdir="$WORK/live-upper",workdir="$WORK/live-work" \
    "$WORK/live-merged"
bash iso/verify-wifi-payload.sh \
    --payload /var/tmp/pwe-wifi-payload/payload --live-root "$WORK/live-merged"
sudo umount "$WORK/live-merged"

# 6. Component tests (includes the payload hook suite)
bash tests/run-component-tests.sh
```

Repacking `pve-installer.squashfs` (zstd level 19, 1 MiB block, `-xattrs`), repacking the hybrid BIOS+UEFI ISO with T2's xorriso options and regenerating checksums are implemented by T8 in `build/build-wifi-iso.sh` (see `docs/iso-build.md`). T4 leaves the official ISO and signed boot chain untouched.

### Useful recovery/debug commands

```bash
# Re-run the installed-system hook on a mounted target during install or on an installed host
chroot /path/to/live bash /usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh --target-root /target
/usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh --target-root /

# Inspect the payload env without jq inside the live env
bash -c 'source /usr/share/proxmox-wifi/share/pwe-wifi-payload.env; declare -p PWE_KVER PWE_BLACKLIST_MODULES PWE_TARGET_PACKAGE_NAMES'

# Regenerate/inspect payload checksums
(cd /var/tmp/pwe-wifi-payload/payload && sha256sum -c SHA256SUMS)
```

## 7. Verification evidence (WSL2 Debian 13.5)

All runs below used the verified official ISO/squashfs payloads, pinned packages and the T3 manifest. Logs are in the T4 handoff artifacts directory; key results:

| Check | Result |
|---|---|
| Payload build (first run / second run with caches) | 35 staged files identical SHA-256 across runs; wl.ko `e7399b7a…68b0`, local .deb `52fab5f6…a993`; all 7 packages pinned; kernel config 29/29 keys match; `manifest=83bddec1…24fd2` |
| Payload auto-build path (artifacts temporarily absent) | `build-wifi-payload.sh` invoked `drivers/broadcom-wl/build-wl.sh`, rebuilt `wl.ko`/`.deb` byte-identical to manifest pins |
| `verify-wifi-payload.sh --payload` | 29 passed / 0 failed |
| `inject-wifi-live.sh` + `--installer-root` verification | 57 passed / 0 failed; second injection no-op patch marker, 57/0 again |
| `--live-root` merged overlay verification | 82 passed / 0 failed: wl vermagic/depends/alias/no-firmware/no-`request_firmware`, cfg80211, depmod/modprobe resolution, 29-key kernel config, blacklist (no tg3), all six tools executable with ELF interpreter/NEEDED libs resolved in overlay, five pinned libraries + symlinks, regdb files/symlinks/hashes, CMS signature valid with signer `CN=benh@debian.org` in cfg80211 built-in trusted keys (`benh@debian.org`, `sforshee`), hook/env/Install.pm present |
| Synthetic installed target built from `pve-base` + kernel package + seven `.deb`s installed by dpkg | 87 passed / 0 failed: target wl.ko/module metadata/depmod/modprobe, blacklist + modules-load (`wl`), runtime `regulatory.db{,.p7s}` through `/etc/alternatives` with pinned hashes + valid signature, all tools/libs, seven dpkg status entries at exact versions, wpasupplicant ifupdown hooks, Broadcom copyright file |
| Hook behavior | Repair run restored deleted wl.ko, iw, blacklist, modules-load and regulatory link, exit 0; conflict test refused to overwrite different modules-load content (exit 1); missing cfg80211 failed closed; `--live-root` mode (no `--payload-dir`) passed; `interfaces`, `interfaces.d/eth0`, `resolv.conf` SHA-256 unchanged before/after all hook runs |
| Negative build tests | Missing driver artifacts (`--no-driver-build`) exit 1 with expected SHA/negative message; kernel release mismatch exit 1 ("incompatible kernel headers"); tampered regulatory SHA exit 1 ("SHA-256 mismatch"); injection on a tree without kernel modules exit 1 |
| Initramfs policy | Extracted official `initrd.img`: 2 passed / 0 failed (no wl.ko/cfg80211/regulatory.db; `initramfs.required=false`) |
| Target pool injection | 7 debs copied, `Packages` 554 -> 561; second run 7 present/0 copied and `Packages` SHA-256 identical; `--iso-tree` verification 44 passed / 0 failed; no conflicting Debian firmware packages |
| Component tests | `bash tests/run-component-tests.sh`: T4-era baseline was `iso/tests/test-wifi-payload.sh` 32/0 (installer/wifi 21, host-net 68, guest-net 82); after T5-T8 rework: T4 payload 33/0, T8 live DHCP fix 42/0, build preflight 21/0, T5 inject 28/0, T7 inject 35/0, T6/T7 hook 81/0, installer backend 82/0, host-net 241/0, guest-net 227/0, guest-net sim 28/0, GUI 11 scenarios/123 checks 0 failed — see `docs/iso-build.md` and `docs/wifi-host-networking.md` §9 for current counts |
| T8 live-boot DHCP fix (rework) | `iso/tests/test-unconfigured-dhcp.sh` 42 passed / 0 failed; real stock `unconfigured.sh` patched in the official installer tree via `iso/inject-live-dhcp.sh` and verified by `iso/verify-wifi-payload.sh --installer-root` (86/0 with payload in the full build); T9 must re-run the live GUI boot with hwsim/Ethernet-less setup |
| Static checks | `bash -n` all scripts; `shellcheck -S warning -x` on all new ISO scripts exits 0 |

### Verified gaps / limitations

- **Full installer execution not yet exercised end-to-end:** the `Install.pm` hook patch applies cleanly to the official 9.3-1 `Install.pm` and the hook itself passed against a realistic target root built from the actual `pve-base`, kernel package and seven packages installed with dpkg; the complete `extract_data()` run occurs in T9.
- **Hardware/runtime unverified:** `modprobe wl`, BCM4360 firmware bring-up, scan and WPA2 association still require T10 (or PCI passthrough in T9). Static ELF/modinfo/depmod evidence is not a hardware success claim.
- **Secure Boot:** unsigned `wl.ko` loads only when UEFI Secure Boot lockdown is off (`CONFIG_MODULE_SIG_FORCE` unset, `LOCK_DOWN_IN_SECURE_BOOT=y`). T10 must check the Mac mini Secure Boot state; disable Secure Boot or sign/MOK-enroll the module otherwise.
- **Kernel updates:** `wl.ko` is pinned to `7.0.14-30-pve`. A kernel update orphans it until `pve-broadcom-sta-wl` is rebuilt against the new headers; hold kernel upgrades on Wi-Fi-only nodes or rebuild.
- **Build toolchain/hash pinning:** exact `wl.ko`/`.deb` hashes correspond to Debian 13.5 + fixed `WORK=/var/tmp/pwe-wlbuild` (T3 verified). A different toolchain/path is intentionally rejected by the manifest pins.
- **Linux Mint:** still not reachable from this session; commands above were verified in WSL2 Debian 13.5 only.
- **Licensing:** do not publish `pve-broadcom-sta-wl`, compiled `wl.ko`, or an ISO containing them without explicit user/legal approval (risk register R4).
