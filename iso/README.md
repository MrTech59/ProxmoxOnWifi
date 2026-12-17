# iso — Wi-Fi payload injection and ISO repackaging helpers

Working directory for low-level Proxmox VE ISO payload modifications. T8 owns
the single hybrid BIOS+UEFI ISO repack; T4 implements the manifest-driven
Wi-Fi payload stages consumed by T8.

## Contents

| Path | Purpose |
|---|---|
| `lib/wifi-payload-common.sh` | Manifest loading/validation, pinned file checks, root-safe symlink resolution, canonical blacklist/modules-load content and regulatory pins |
| `build-wifi-payload.sh` | Build a deterministic payload from `drivers/wifi-driver-manifest.json`: kernel-config check, pinned `wl.ko`/local `.deb` (reuse or rebuild via `drivers/broadcom-wl/build-wl.sh`), seven pinned target packages, live files, hook + generated env, `Packages.stanzas`, checksums |
| `inject-wl-installer.sh` | Low-level `wl.ko` + blacklist + `depmod` injection into an extracted `pve-installer.squashfs` tree (T3 helper, called by `inject-wifi-live.sh`) |
| `inject-wifi-live.sh` | Apply the full payload to an extracted `pve-installer.squashfs` tree: `wl.ko`, tools, libraries, wireless-regdb files/symlinks, hook + env, minimal `Install.pm` hook patch, T5 Wi-Fi installer stage (via `inject-wifi-installer.sh`), T6 host Wi-Fi persistence payload (via `inject-hostnet-live.sh`), then verify |
| `inject-wifi-installer.sh` | Inject the T5 graphical Wi-Fi stage into an extracted `pve-installer.squashfs` tree: stage CLI/libs/templates, `WiFi.pm`, `wifi.htm`, conditional `proxinstall` `wifi` step patch; fail-closed and idempotent (requires T4 live tools/`wl.ko`) |
| `inject-hostnet-live.sh` | Inject the T6 host Wi-Fi persistence payload under `usr/share/proxmox-wifi/host-net/` (apply/recover/firstboot/repair, common lib, interfaces helper, templates, README); fail-closed/idempotent; requires the T4 target hook to contain the T6 host-net invocation (rebuild payload) |
| `inject-wifi-target-pool.sh` | Copy the seven `.deb`s into `<iso-tree>/proxmox/packages` and update `Packages` atomically/idempotently |
| `payload/pwe-wifi-payload-apply.sh` | Installed-system hook (runs from `Proxmox::Install::extract_data()` via the patch, or manually): installs/repairs/preserves target `wl.ko`, modprobe blacklist, `modules-load.d` autoload, regulatory links, tools/libs, depmod metadata; checks package registration; then, only if `<state-dir>/result.env` exists, invokes the T6 host-net apply hook to write persistent Wi-Fi networking. Without a Wi-Fi result (Ethernet fallback) network config is untouched |
| `patches/install-pm-wifi-payload-hook.patch` | Minimal `Proxmox/Install.pm` diff invoking the hook after package configuration |
| `verify-wifi-payload.sh` | Independent pass/fail verifier for payload, installer root, merged live root, installed target root, initrd policy and ISO package pool; also checks the T6 host-net invocation and injected host-net files; exits non-zero on any FAIL |
| `tests/test-wifi-payload.sh` | Component tests for the T4 hook and fail-closed entry points (no root/hardware/network required) |
| `tests/test-wifi-installer-inject.sh` | Component tests for `inject-wifi-installer.sh`: fixture injection, patch markers, idempotency, conflict/partial-patch fail-closed paths |
| `tests/test-hostnet-hook.sh` | Component tests for T6 `inject-hostnet-live.sh` injection and the target-hook → host-net apply integration (selected Wi-Fi vs no-result Ethernet fallback vs missing-hook fail-closed) |

## Exact commands (run in WSL Debian 13.5)

```bash
cd /mnt/g/Dev/ProxmoxWifiEdition
ISO=/mnt/g/pwe-t2/proxmox-ve_9.3-1.iso
WORK=/var/tmp/pwe-t4
ISO_TREE=$WORK/iso-tree

# 1. Verified official ISO + package pool extraction (outside the repo)
echo "cc4fc97b9ac3a5712ad5b665195753571923a18e11f5c2ebb113fdc29a50bd36  $ISO" | sha256sum -c -
mkdir -p "$ISO_TREE"
xorriso -osirrox on -indev "$ISO" -extract /proxmox/packages "$ISO_TREE/proxmox/packages"
xorriso -osirrox on -indev "$ISO" \
    -extract /pve-installer.squashfs "$WORK/pve-installer.squashfs" \
    -extract /pve-base.squashfs "$WORK/pve-base.squashfs" \
    -extract /boot/initrd.img "$WORK/initrd.img"

# 2. Build the pinned payload (adds --iso-tree/--pool-dir only for the two
#    libnl packages already present in the official pool)
bash iso/build-wifi-payload.sh --iso-tree "$ISO_TREE"
# -> /var/tmp/pwe-wifi-payload/payload

# 3. Inject live installer squashfs tree (root preserves ownership)
unsquashfs -no-progress -d "$WORK/installer-sqfs" "$WORK/pve-installer.squashfs"
unsquashfs -no-progress -d "$WORK/base-sqfs" "$WORK/pve-base.squashfs"
sudo bash iso/inject-wifi-live.sh "$WORK/installer-sqfs" /var/tmp/pwe-wifi-payload/payload

# 4. Add target packages + Packages stanzas to the extracted ISO tree
bash iso/inject-wifi-target-pool.sh "$ISO_TREE" /var/tmp/pwe-wifi-payload/payload

# 5. Verify payload, installer tree, installed target, initrd policy, ISO pool
bash iso/verify-wifi-payload.sh \
    --payload /var/tmp/pwe-wifi-payload/payload \
    --installer-root "$WORK/installer-sqfs" \
    --target-root "$WORK/target-root" \
    --initrd-root "$WORK/initrd-root" \
    --iso-tree "$ISO_TREE"

# 6. Verify the merged live overlay (pve-base + injected pve-installer)
mkdir -p "$WORK/live-{upper,work,merged}"
mkdir -p "$WORK/initrd-root"
(cd "$WORK/initrd-root" && zstd -dc "$WORK/initrd.img" | cpio -idm --no-absolute-filenames)
sudo mount -t overlay overlay \
    -o lowerdir="$WORK/installer-sqfs:$WORK/base-sqfs",upperdir="$WORK/live-upper",workdir="$WORK/live-work" \
    "$WORK/live-merged"
bash iso/verify-wifi-payload.sh \
    --payload /var/tmp/pwe-wifi-payload/payload --live-root "$WORK/live-merged"
sudo umount "$WORK/live-merged"
```

## What gets added

Live overlay (`pve-installer.squashfs`):

- `usr/lib/modules/7.0.14-30-pve/updates/dkms/wl.ko` (SHA-256 `e7399b7a…68b0`) + `/usr/lib/modprobe.d/pve-broadcom-sta-wl.conf` + regenerated depmod metadata.
- `wpa_supplicant`, `wpa_cli`, `wpa_action`, `wpa_passphrase`, `iw`, `rfkill`; `libnl-3`, `libnl-genl-3`, `libnl-route-3`, `libpcsclite`, `libpcsclite_real`; optional `/etc/libnl-3/{classid,pktloc}`.
- `usr/lib/firmware/regulatory.db{,.p7s}-debian` plus relative `regulatory.db*` symlinks (no external driver firmware; `wl.ko` embeds it).
- `usr/share/proxmox-wifi/bin/pwe-wifi-payload-apply.sh`, generated `usr/share/proxmox-wifi/share/pwe-wifi-payload.env`, and the `Install.pm` hook patch.
- T5 Wi-Fi installer stage (added by the same `inject-wifi-live.sh` call): `/usr/share/proxmox-wifi/{bin/pwe-wifi-stage.sh,lib/*.sh,templates/interfaces-wifi.tpl}`, `/usr/share/perl5/Proxmox/Install/WiFi.pm`, `/var/lib/proxmox-installer/html/wifi.htm`, and the conditional `wifi` step patch in `/usr/bin/proxinstall`.
- T6 host Wi-Fi persistence payload: `/usr/share/proxmox-wifi/host-net/{bin/pwe-host-net-{apply,recover,firstboot,repair}.sh,lib/pwe-hostnet-{common.sh,interfaces.pl},templates/{interfaces-wifi.tpl,proxmox-wifi-recover.service,proxmox-wifi-verify.service,dhclient-exit-proxmox-wifi.sh},README.md}`. During `extract_data()` the target hook calls `host-net/bin/pwe-host-net-apply.sh --target-root /target --state-dir /run/proxmox-wifi` only when `/run/proxmox-wifi/result.env` exists, writing the mode-0600 Wi-Fi drop-in, safe `/etc/network/interfaces` rewrite, `.link`/pin reconciliation, DNS, recovery/verify units and runtime tools (see `docs/wifi-host-networking.md`). Rebuild the payload from current repo sources before injecting: a pre-T6 payload hook is rejected.

Initramfs: intentionally unchanged (`deployment.initramfs.required=false`);
verification fails on a partial wireless injection and accepts the untouched
official initrd.

Target package pool: `pve-broadcom-sta-wl_6.30.223.271-30~bpo13+1+pwe1_amd64.deb`,
`wpasupplicant_2.10-24+deb13u2_amd64.deb`, `iw_6.9-1_amd64.deb`,
`rfkill_2.41.5-0+deb13u1_amd64.deb`, `wireless-regdb_2026.09.03-1~deb13u1_all.deb`,
`libnl-genl-3-200_3.7.0-2_amd64.deb`, `libpcsclite1_2.3.3-1_amd64.deb` plus matching
`Packages` stanzas (554 -> 561 entries). `libnl-3-200` and `libnl-route-3-200`
are already in the official pool and are not duplicated. `dists/trixie` is
intentionally left unchanged because the installer does not use it.

## Fail-closed and idempotency properties

- Build fails on missing manifest/schema fields, kernel headers/config mismatch, absent driver artifacts when `--no-driver-build` is set, SHA-256/size mismatch on any `.deb`, wrong package control fields, missing/tampered regulatory files, or a non-https package URL. Re-running reuses verified caches and produces identical payload contents (35 staged files verified identical across runs).
- Live injection fails on wrong kernel module tree/missing `cfg80211.ko`, conflicting existing file/symlink, failed/mangled `Install.pm` patch, and runs verification before returning success. Re-running leaves identical files untouched and detects the existing patch marker.
- Stage injection (`inject-wifi-installer.sh`) fails closed on missing T4 tools/`wl.ko`, conflicting destination files, modified/partially patched/unsupported `proxinstall`, or a failed patch dry-run; it verifies file hashes/modes, `bash -n`, and exact `proxinstall` markers, and is idempotent on identical inputs.
- Target pool injection fails on conflicting `.deb` content or conflicting `Packages` stanza (same package, different version/SHA256); re-running is a no-op.
- Target hook fails on missing kernel tree/`cfg80211.ko`, missing or mismatched `wl.ko`, conflicting blacklist/autoload/regulatory content, missing payload files, missing required package registrations (unless `--allow-missing-packages`), failed depmod/modprobe metadata, or a selected Wi-Fi result without the host-net hook. The T4 hook itself never overwrites unexpected content and never edits `/etc/network/interfaces*` or `/etc/resolv.conf`; only the T6 host-net apply delegated to when a Wi-Fi result exists changes network configuration (validated, fail-closed and idempotent).
- Verification prints `ok`/`FAIL` lines per environment and exits non-zero if any check fails.

See `docs/wifi-payload-integration.md` for the T4 modification list, hook semantics, verification evidence and gaps, `docs/wifi-installer.md` for the T5 installer stage flow/injection/tests, `docs/wifi-host-networking.md` for T6 persistent host Wi-Fi networking (templates, service ordering, recovery/Ethernet fallback, exact commands and tests), and `docs/wifi-driver.md` §7 for the T3 manifest rules. Hybrid BIOS+UEFI repacking and the single-ISO build entry point belong to T8; no prebuilt ISO or proprietary driver binary is tracked in this repository.
