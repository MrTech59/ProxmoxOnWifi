# Proxmox Wi-Fi Edition ISO build pipeline (T8 / Milestone 7)

**Scope:** build one reproducible, hybrid BIOS+UEFI Proxmox Wi-Fi Edition ISO from the official Proxmox VE 9.3-1 ISO by consuming the T4-T7 components (`wl` driver/userspace payload, graphical Wi-Fi installer stage, persistent host Wi-Fi networking, routed/NAT guest networking), the T9-F5 live-boot pre-GUI DHCP fix, and the pinned target package pool.

**Entry point:** `build/build-wifi-iso.sh`

**Verified environment:** WSL2 Debian 13.5 (trixie), kernel `6.18.33.2-microsoft-standard-WSL2` x86_64, pinned toolchain from `build/versions/debian-13.5.tsv` (`xorriso 1.5.6-1.2+b1`, `squashfs-tools 1:4.6.1-1`, zstd 1.5.7, kmod 34.2, jq 1.7.1), native ext4 workspace. The Linux Mint 22.3 desktop remains unreachable from this session; use `ubuntu-24.04.tsv` and the same commands there.

**Status:** End-to-end build implemented and exercised. Produces a single hybrid BIOS+UEFI ISO, `SHA256SUMS` and a deterministic manifest. Two independent rebuilds produce byte-identical ISOs (see §7 for recorded hashes). The build verifies every `/proxmox/packages` entry and the pinned `/dists/trixie` Release/Packages content in the official tree, after target-pool injection and in the output ISO (554 → 561 pool entries, 327 dists entries; 111 output checks). The T9 rework ISO includes the T5/T6/T7 fixes (F1 live `/dev/fd`, F2 ISC dhclient timeout, F3 `Type=wlan` pins, F4 association-aware boot verify) and the T8 live-boot pre-GUI DHCP fix (T9 F5). QEMU BIOS/UEFI boot/install re-verification is T9; physical Macmini7,1 testing is T10. No hardware boot success is claimed here.

> **Licensing:** the ISO contains the proprietary Broadcom `wl` module and `pve-broadcom-sta-wl` `.deb`. Do not commit build outputs, `wl.ko`/`.deb`, or publish an ISO containing them without explicit legal/user approval. See `docs/wifi-driver.md` and `docs/risk-register.md`.

---

## 1. Files owned by T8

| Path | Purpose |
|---|---|
| `build/build-wifi-iso.sh` | Single build entry point: preflight validation, official-ISO extraction, package-pool/dists integrity verification, payload build, T4-T7 live/target injection, deterministic squashfs/ISO repack, full output validation, manifest/checksums publication |
| `iso/inject-live-dhcp.sh` | Idempotent, fail-closed injection of the T9-F5 live-boot DHCP patch into `usr/sbin/unconfigured.sh` (called by `iso/inject-wifi-live.sh`; pins stock SHA-256 `51ad3394923ef5567ccc0a021f3b3c363e123339ca648a8a131154a6723d5019`) |
| `iso/patches/unconfigured-live-dhcp.patch` | Minimal `unconfigured.sh` diff: pre-GUI DHCP probe restricted to wired Ethernet links (requested VLAN links preserved), bounded with `timeout 30`, non-fatal on failure/timeout |
| `iso/tests/test-build-wifi-iso.sh` | Self-contained fail-closed tests for CLI, manifest pins, workspace/output safety, official-ISO size/SHA-256 checks and package-pool/dists verifier fixtures (42 checks; wired into `tests/run-component-tests.sh`) |
| `iso/tests/test-unconfigured-dhcp.sh` | Patch application/idempotency/fail-closed tests plus functional tests of the patched DHCP block (wired-only selection, wireless/hwsim exclusion, VLAN preservation, timeout 30, non-fatal failure; 42 checks) |

T8 changes no Proxmox installer GUI/perl logic, T4-T7 scripts/templates, driver pins, boot files, kernel or initrd. Its only live-environment change besides orchestration is the documented pre-GUI DHCP patch in `unconfigured.sh` (T9 F5), required so Wi-Fi-only hosts reach the installer GUI.

---

## 2. Prerequisites

### 2.1 Official Proxmox VE ISO

The manifest pins the source ISO:

| Item | Value |
|---|---|
| Filename | `proxmox-ve_9.3-1.iso` |
| URL | `https://download.proxmox.com/iso/proxmox-ve_9.3-1.iso` |
| Size | `1808074752` bytes |
| SHA-256 | `cc4fc97b9ac3a5712ad5b665195753571923a18e11f5c2ebb113fdc29a50bd36` |
| Volume ID / UUID | `PVE` / `2026-11-25-12-34-37-00` |
| PVD creation/modification date | `2026112512343700` |

Download and verify (commands from `docs/iso-architecture.md` §1.2):

```bash
mkdir -p ~/pwe-build/download
cd ~/pwe-build/download
curl -fL --retry 3 -o proxmox-ve_9.3-1.iso https://download.proxmox.com/iso/proxmox-ve_9.3-1.iso
curl -fsSL -o proxmox-ve_9.3-1.iso.sha256 https://download.proxmox.com/iso/proxmox-ve_9.3-1.iso.sha256
sha256sum -c proxmox-ve_9.3-1.iso.sha256
```

The build re-checks size, SHA-256, volume label/UUID and PVD dates before extracting. A verified local copy used in T8 is `~/pwe-build/t3-iso/iso-fresh-copy.iso` (SHA-256 `cc4fc97b…50bd36`). Always hash-check any copy; a corrupted copy must not be used.

### 2.2 Pinned build toolchain

```bash
sudo ./build/bootstrap-build-env.sh
./build/check-build-env.sh
```

`build-wifi-iso.sh` runs `build/check-build-env.sh` itself and fails closed on any tool/version/asset mismatch (94 checks on Debian 13.5). Required utilities include `xorriso`, `mksquashfs`/`unsquashfs`, `zstd`, `cpio`, `patch`, `modinfo`, `nm`, `dpkg-deb`, `blkid`, `mtools` (`mcopy`), `jq`, `python3`, `paste`, `seq`, `git`.

### 2.3 Execution context

- Run as **root** (`sudo`): extracting/repacking squashfs must preserve root ownership, modes and xattrs.
- Run from a **clean checkout** (no tracked or untracked changes). For development builds only, `--allow-dirty` is available and records `source.git_dirty: true` in the manifest.
- The **work directory must be on a native Linux filesystem** (ext4/btrfs/xfs) that preserves root ownership, modes and xattrs. The script preflights this and refuses `/mnt/<drive>` drvfs/9p on WSL. On Linux Mint the default ignored `<repo>/iso-work` is suitable; on WSL with the repo on `/mnt/g`, pass an ext4 path such as `--work /var/tmp/pwe-t8-build/work`.
- Disk headroom: ~7 GB for work peak (ISO tree 1.7 GB, installer tree ~2.2 GB, initrd ~0.35 GB, repacked squashfs ~0.66 GB, temporary squashfs re-extraction check ~2.1 GB during repack verification; validation extracts ~1.7 GB including the full `/proxmox/packages` and `/dists/trixie` trees) plus 1.8 GB for the output ISO. Allow ≥12 GB free for work+output, plus the 1.8 GB official ISO and payload/driver caches.
- Output directory may be on any writable filesystem (e.g. `/mnt/g/...`); outputs are never uploaded automatically.
- Payload/driver caches default to `/var/tmp/pwe-wifi-payload` and `/var/tmp/pwe-wlbuild` (T4/T3 defaults). They can be relocated with `--payload-work` / `--driver-work`.

---

## 3. Build command

From the repository root:

```bash
# Default ignored workspace (<repo>/iso-work) and output (<work>/out)
sudo bash build/build-wifi-iso.sh --iso /path/to/proxmox-ve_9.3-1.iso

# Explicit workspace/output (required when the repo is on WSL /mnt/<drive>)
sudo bash build/build-wifi-iso.sh \
  --iso /path/to/proxmox-ve_9.3-1.iso \
  --work /var/tmp/pwe-t8-build/work \
  --out /var/tmp/pwe-t8-build/out
```

Options:

| Option | Meaning |
|---|---|
| `--iso FILE` | Official Proxmox VE ISO. If omitted, looks for `<work>/download/proxmox-ve_9.3-1.iso` or `<work>/proxmox-ve_9.3-1.iso`. |
| `--work DIR` | Workspace (default `<repo>/iso-work`, which is gitignored). Must be ignored if inside the repo and must be a native Linux filesystem. |
| `--out DIR` | Output directory (default `<work>/out`). Must be ignored if inside the repo. |
| `--manifest FILE` | Driver manifest override (default `drivers/wifi-driver-manifest.json`). |
| `--payload-work DIR` | Payload builder work/cache (default `/var/tmp/pwe-wifi-payload`). |
| `--driver-work DIR` | Driver build work with pinned `wl.ko`/`.deb` (default `/var/tmp/pwe-wlbuild`). |
| `--no-driver-build` | Fail closed if pinned driver artifacts are absent/mismatched instead of rebuilding them from pinned source. |
| `--allow-dirty` | Development only: allow modified/untracked source files; manifest marks `source.git_dirty=true`. |
| `--cleanup` | Remove heavy intermediate trees after successful publication (keeps ISO, checksums, manifest and logs). |
| `--help` | Show usage. |

The official ISO is never modified. All work directories are recreated cleanly at build start; a failed build leaves any previously published output files untouched, and temporary output files are removed on exit.

---

## 4. Outputs and manifest

Outputs in `--out`:

| File | Content |
|---|---|
| `proxmox-ve_9.3-1-pwe1-amd64.iso` | Single custom hybrid BIOS+UEFI ISO |
| `proxmox-ve_9.3-1-pwe1-amd64.iso.manifest.json` | Deterministic build manifest (version/kernel/driver/firmware/packages/modifications/checksum/boot/reproducibility) |
| `SHA256SUMS` | `sha256sum`-compatible one-line checksum file for the ISO |

All three are gitignored (`*.iso`, `*.manifest.json`, output/workspace directories). Logs remain under `<work>/logs` unless the workspace is cleaned by the caller.

Key manifest fields:

- `proxmox.version`, `proxmox.base_iso.{filename,url,sha256,size_bytes,volume_id,volume_uuid,modification_date}`
- `proxmox.kernel.{release,architecture,package_version,signed_package}`
- `driver.{name,package,upstream_version,source_package,source_version,module,package_deb,firmware,license}` (driver firmware is embedded in `wl.ko`; `external_files_required: false`)
- `firmware.regulatory_database.{package,version,filename,sha256,signer,runtime_paths}`
- `target_pool.{base_package_stanzas=554,added_packages=7,total_package_stanzas=561,packages[]}`
- `payload.{driver_manifest_sha256,payload_manifest_sha256,live_file_count,components}` (`components.live_dhcp_wired_only=true` records the `unconfigured.sh` fix)
- `squashfs.{sha256,size_bytes,compression,compression_level,block_size,xattrs,exportable_nfs}`
- `boot.{volume_id,volume_uuid,modification_date,bios_el_torito,uefi_el_torito,hybrid}`
- `modifications.{iso_modified[],iso_added[],live_squashfs_added[],live_squashfs_modified[],boot_chain_unchanged[],initramfs_unchanged,base_squashfs_unchanged,dists_trixie_unchanged}`
- `reproducibility.{deterministic,source_date_epoch,timestamp_utc,strategy,verification}`
- `verification.{output_iso_checks_passed,output_iso_checks_failed,payload_and_injection_checks_passed,payload_and_injection_checks_failed,repacked_squashfs_content_verified,bios_el_torito,uefi_el_torito,hybrid_system_area,boot_chain_files_unchanged,package_pool_all_entries_verified,dists_trixie_content_verified,sha256sums_verified}`
- `package_pool_all_entries_verified=true` means every `/proxmox/packages` `.deb` listed in `Packages` matched its stanza SHA-256/size in the official tree (554 entries), after target injection (561 entries) and after extraction from the output ISO; `dists_trixie_content_verified=true` means the pinned `dists/trixie/Release` SHA-256, its `Packages`/`Packages.gz` hashes and all 327 dists package entries matched in the official tree, updated tree and output ISO.
- `source.{git_commit,git_dirty,driver_manifest_filename,driver_manifest_sha256}`
- `toolchain.{lock,xorriso_version,xorriso_package_version,mksquashfs_version,squashfs_tools_package_version}`
- `output.{iso_filename,iso_sha256,iso_size_bytes,sha256sums_filename,build_manifest_filename}`

Quick checks:

```bash
OUT=/var/tmp/pwe-t8-build/out
cd "$OUT"
sha256sum -c SHA256SUMS
jq '{pve:.proxmox.version,kernel:.proxmox.kernel.release,driver:.driver.upstream_version,
     regdb:.firmware.regulatory_database.version,total_packages:.target_pool.total_package_stanzas,
     modifications:.modifications,boot:.boot,sha256:.output.iso_sha256,
     verification:.verification}' proxmox-ve_9.3-1-pwe1-amd64.iso.manifest.json
```

The manifest contains no wall-clock timestamps or absolute workspace paths, so identical source/inputs produce identical manifests. A clean checkout records `"git_dirty": false`; `--allow-dirty` records `true`.

---

## 5. Build pipeline (exact steps)

1. **Preflight (fail closed):**
   - Load/validate `drivers/wifi-driver-manifest.json` fields: Proxmox 9.3-1, kernel `7.0.14-30-pve` (`arch amd64`), `wl` driver/broadcom-sta, pinned `wl.ko`/`.deb` hashes/sizes, wireless-regdb pins, exactly seven target packages, one local `pve-broadcom-sta-wl`.
   - Reject unclean git tree unless `--allow-dirty`; reject work/out paths that are `/`, the repo root, internal work subpaths, or inside the repo without gitignore.
   - Verify official ISO file existence, size, SHA-256, `blkid` label `PVE` / UUID `2026-11-25-12-34-37-00`, and xorriso PVD creation/modification time `2026112512343700`.
   - Require root; preflight work-dir root ownership/mode preservation and xattrs; run `build/check-build-env.sh`.
2. **Extract official ISO and verify pool/dists content:** `xorriso -osirrox on -indev "$ISO" -extract / "$ISO_TREE"`. Verify 554 `Packages:` stanzas, original `pve-installer.squashfs` SHA-256 `9bbcc0e4…99c1a4` and `pve-base.squashfs` SHA-256 `d903e63d…0fca4` (T2 architecture pins), record SHA-256 values of the protected boot chain files, verify every `/proxmox/packages` `.deb` against its `Packages` stanza (SHA-256, size, entry count, no extra/missing files, safe paths; 554 entries), and verify `/dists/trixie` (pinned `Release` SHA-256 `2b31d1fd…01c9`, `Packages` and `Packages.gz` pinned by the Release `SHA256` section, all 327 dists package entries including symlinks to `/proxmox/packages`).
3. **Build payload from current sources:** `iso/build-wifi-payload.sh --manifest … --work /var/tmp/pwe-wifi-payload --out …/payload --driver-work /var/tmp/pwe-wlbuild --iso-tree "$ISO_TREE"`. Verifies kernel config, `wl.ko`/`.deb` pins (or rebuilds via `drivers/broadcom-wl/build-wl.sh`), seven target `.deb` hashes/control fields, regulatory DB files, and stages live files + hook + env + `Packages.stanzas`; payload `.pwe-wifi-payload` must equal the driver manifest SHA-256. `--no-driver-build` makes missing/mismatched driver artifacts fatal instead of rebuilding.
4. **Unsquash installer + inject T4-T7 live payload and live DHCP fix:** single-threaded `unsquashfs -p 1 -no-progress -d "$INSTALLER_TREE" "$ISO_TREE/pve-installer.squashfs"`, then `iso/inject-wifi-live.sh "$INSTALLER_TREE" "$PAYLOAD_DIR" --manifest …` (wl.ko + blacklist + depmod, tools/libs/regdb, hook+env, Install.pm hook, `unconfigured.sh` wired-only/bounded/non-fatal pre-GUI DHCP patch via `iso/inject-live-dhcp.sh`, T5 stage/proxinstall patch, T6 host-net, T7 guest-net, with its own installer verification). Tree inventory diff before/after must show no removals, exactly expected files added/modified, including `wl.ko`, `proxmox-wifi` hooks/stage/host-net/guest-net, `/usr/bin/proxinstall`, `/usr/share/perl5/Proxmox/Install.pm` and `/usr/sbin/unconfigured.sh` (54 added, 14 modified in verified run).
5. **Inject target package pool:** `iso/inject-wifi-target-pool.sh "$ISO_TREE" "$PAYLOAD_DIR" --manifest …`. Inventory diff must show exactly the seven `.deb` files added and only `/proxmox/packages/Packages` modified; no removals; Packages count `554 -> 561`. Re-verify the full pool (561 entries) and unchanged `dists/trixie` (327 entries). `dists/trixie` is intentionally untouched (installer does not use it).
6. **Initrd + payload verification:** extract `boot/initrd.img` (zstd cpio) to verify the unchanged-initrd policy; run `iso/verify-wifi-payload.sh --payload … --installer-root … --initrd-root … --iso-tree …` and require `RESULT: PASS` (86 checks in verified run, including the `unconfigured.sh` pre-GUI DHCP fix checks).
7. **Repack `pve-installer.squashfs`:**
   - Generate a deterministic path-sorted priority file for `mksquashfs -sort` (28,431 entries, priorities 1..N, spaces escaped; paths with leading/trailing whitespace, tabs or backslashes are rejected).
   - `mksquashfs "$INSTALLER_TREE" "$NEW_SQFS" -noappend -comp zstd -Xcompression-level 19 -b 1048576 -xattrs -exports -mkfs-time 1795610077 -all-time 1795610077 -root-time 1795610077 -sort "$SORT_FILE"`.
   - Verify superblock: SQUASHFS 4:0, zstd level 19, 1 MiB block, NFS-exportable, xattrs compressed, duplicates removed.
   - **Full content/metadata verification:** re-extract the new squashfs with `unsquashfs -p 1` into a temporary directory and compare sorted SHA-256 manifests and metadata (type/mode/uid/gid/path/symlink target) against the verified installer tree. Any mismatch aborts before packaging.
   - Replace `ISO_TREE/pve-installer.squashfs` atomically with the new 0444 image.
8. **Normalize tree and repack ISO:** set all ISO-tree regular files 0444, directories 0555, verify root ownership, normalize all mtimes (including symlinks) to epoch `1795610077` (2026-11-25T12:34:37Z), then run the pinned `xorriso -as mkisofs` command in §6.
9. **Validate output ISO, build manifest, publish atomically:** extract critical files plus the full `/proxmox/packages` and `/dists/trixie` trees from the new ISO and run 111 validation checks (§6, §8), including all-entry pool (561) and dists/trixie (327) content verification; generate deterministic manifest; write temporary ISO/SHA256SUMS/manifest, atomically rename into `--out`, and run `sha256sum -c SHA256SUMS`.

On failure no partial ISO/manifest/checksum is published; temporary files are removed by the exit trap.

---

## 6. Boot chain, volume metadata and system preservation

ISO repack command (run by the build script after normalization):

```bash
xorriso -as mkisofs \
  -r \
  -V PVE \
  --modification-date=2026112512343700 \
  --set_all_file_dates 2026.11.25.123437 \
  --gpt_disk_guid d074aae966b58f468007ee72a16b1a3a \
  --grub2-mbr --interval:local_fs:0s-15s:zero_mbrpt,zero_gpt,zero_apm:"$OFFICIAL_ISO" \
  --protective-msdos-label \
  -partition_cyl_align off \
  -partition_offset 0 \
  -partition_hd_cyl 108 \
  -partition_sec_hd 32 \
  -apm-block-size 2048 \
  -hfsplus \
  -efi-boot-part --efi-boot-image \
  -c /boot/boot.cat \
  -b /boot/grub/i386-pc/eltorito.img \
  -no-emul-boot -boot-load-size 4 -boot-info-table --grub2-boot-info \
  -eltorito-alt-boot \
  -e /efi.img -no-emul-boot -boot-load-size 16384 \
  -o "$OUT_ISO" "$ISO_TREE"
```

Preserved properties (verified by output validation):

- **Volume:** ID `PVE`, filesystem UUID `2026-11-25-12-34-37-00`, creation/modification date `2026112512343700`; `.disk/2026-11-25-12-34-37-00.uuid` exists; `blkid` reports label `PVE` and the same UUID.
- **BIOS El Torito:** catalog `/boot/boot.cat`; entry 1 platform BIOS, load size 4 sectors, image `/boot/grub/i386-pc/eltorito.img`, options `boot-info-table grub2-boot-info`.
- **UEFI El Torito:** entry 2 platform UEFI, load size 16384 sectors, image `/efi.img`; ESP contains `EFI/BOOT/BOOTX64.EFI`, `EFI/BOOT/grubx64.efi`, `EFI/BOOT/grub.cfg`; the inner `grub.cfg` matches `/efi/boot/grub.cfg` and searches `--fs-uuid --set=root 2026-11-25-12-34-37-00`.
- **Hybrid layout:** system area summary `MBR protective-msdos-label grub2-mbr cyl-align-off GPT APM`; protective MBR partition; GPT disk GUID pinned to official raw value `d074aae966b58f468007ee72a16b1a3a` (RFC 4122 `e9aa74d0-b566-468f-8007-ee72a16b1a3a`); GPT EFI partition 636+16384 sectors pointing at `/efi.img`; GPT/APM HFS+ partition present; APM block size 2048.
- **Unchanged protected files** (SHA-256 compared against the official tree): `boot/linux26`, `boot/initrd.img`, `boot/grub/grub.cfg`, `boot/grubx64.efi.signed`, `boot/memtest86+x86_64`, `efi.img`, `efi/boot/bootx64.efi`, `efi/boot/grubx64.efi`, `efi/boot/grub.cfg`, `pve-base.squashfs`, `System/Library/CoreServices/boot.efi`. Kernel, initrd, signed shim/GRUB, GRUB menu and `pve-base.squashfs` are not modified.
- **`dists/trixie`** and the 554 original packages are untouched and content-verified: every pool `.deb` matches its `Packages` SHA-256/size (554 official → 561 after adding the seven Wi-Fi packages) and `dists/trixie` matches its pinned `Release` + `Packages` hashes for all 327 entries, in the official tree, the updated tree and the published ISO. The seven added `.deb`s and rewritten `Packages` index live in `/proxmox/packages`.
- **MBR CHS geometry:** the larger custom ISO exceeds the official 1024-cylinder geometry at 108 heads, so xorriso deterministically selects 109 heads per cylinder with 32 sectors/head (still `cyl-align-off`); GPT/APM/El Torito layout and boot entries are preserved. This differs from the official layout only in that geometry field.
- The custom ISO is **not covered by Proxmox's detached signature**; `SHA256SUMS` and the build manifest are the integrity record.

---

## 7. Reproducibility

Determinism controls in the build:

1. **Fixed ISO volume metadata:** `--modification-date=2026112512343700` gives filesystem UUID `2026-11-25-12-34-37-00`; UEFI `grub.cfg` and `.disk/<uuid>.uuid` remain valid without rewriting.
2. **Pinned GPT disk GUID:** `--gpt_disk_guid d074aae966b58f468007ee72a16b1a3a` (raw 32-hex form accepted by xorriso) matches the official ISO's GPT disk GUID; partition GUIDs derive deterministically.
3. **Fixed Rock Ridge file dates:** `--set_all_file_dates 2026.11.25.123437` overrides mtime/atime/ctime in the ISO, removing current-time ctime records. Tree timestamps are also normalized to epoch `1795610077` and modes to root-owned `0444` files / `0555` directories, with rationalized Rock Ridge (`-r`).
4. **Single-threaded unsquashfs:** `unsquashfs -p 1` is required. With `squashfs-tools 4.6.1`, default multi-processor extraction produced nondeterministic file content/corruption (including failure to decompress valid blocks) and was rejected; `-p 1` verified identical across repeated extractions.
5. **Deterministic squashfs layout:** `mksquashfs -sort` is fed a complete, C-locale path-sorted priority list (every file/directory/symlink gets a unique priority; spaces escaped) so filesystem readdir order cannot affect traversal/inode/fragment order. `-mkfs-time`, `-all-time`, `-root-time` are all `1795610077`; compression is pinned to `zstd -19`, 1 MiB blocks, xattrs, exports, duplicate removal.
6. **Deterministic payload:** `iso/build-wifi-payload.sh` pins manifest/deb/tool/regdb hashes and produces stable live files/hook/env; payload manifest SHA is checked.
7. **Locale/timezone:** `LC_ALL=C`, `TZ=UTC`, `umask 022`.
8. **No volatile manifest fields:** no wall-clock timestamps or absolute paths; manifest depends only on inputs, checksums and source commit/dirty state.
9. **Full squashfs verification:** re-extract and compare the repacked squashfs to the installer tree before packaging, so corrupted output fails closed.

### Rebuild demonstration

Run two independent clean builds (different output dirs; same source/toolchain/ISO):

```bash
sudo bash build/build-wifi-iso.sh --iso /path/to/proxmox-ve_9.3-1.iso \
  --work /var/tmp/pwe-t8-build/work --out /var/tmp/pwe-t8-build/out1
sudo bash build/build-wifi-iso.sh --iso /path/to/proxmox-ve_9.3-1.iso \
  --work /var/tmp/pwe-t8-build/work --out /var/tmp/pwe-t8-build/out2
sha256sum /var/tmp/pwe-t8-build/out{1,2}/proxmox-ve_9.3-1-pwe1-amd64.iso
cmp /var/tmp/pwe-t8-build/out1/proxmox-ve_9.3-1-pwe1-amd64.iso \
    /var/tmp/pwe-t8-build/out2/proxmox-ve_9.3-1-pwe1-amd64.iso && echo BIT_IDENTICAL
diff -u /var/tmp/pwe-t8-build/out1/proxmox-ve_9.3-1-pwe1-amd64.iso.manifest.json \
        /var/tmp/pwe-t8-build/out2/proxmox-ve_9.3-1-pwe1-amd64.iso.manifest.json \
  && echo MANIFESTS_IDENTICAL
```

Recorded T8 rework evidence (WSL2 Debian 13.5, native ext4 workspace, verified official ISO `cc4fc97b…50bd36`; see `C:\Users\Connor\AppData\Local\Temp\helix-teamwork\0bc06ea9-7c6d-4ad2-bf74-d3a43b7f0d0c\t8-rework-artifacts`):

- Two consecutive clean-tree rebuilds from commit `e1beb24…` (independent workspaces/outputs `/var/tmp/pwe-t8-rework2/clean{1,2}-{work,out}`, `source.git_dirty: false`, verified official ISO `cc4fc97b…50bd36`) produced **bit-identical ISO files** and are also bit-identical to the prior T8 rework reference build (commit `0d33ed1…`):
  - ISO SHA-256: `39570a8561f611c842eff14298b04aa9a5eb8cb548737f70247bcf2fd0d5d71b`
  - ISO size: `1815162880` bytes (886,310 × 2048-byte blocks)
  - `/pve-installer.squashfs` SHA-256: `8243a67fc29226d2070f028e51d3c1acda05edd7e4b4cb0bce0bebc45fa7da30` (689,561,600 bytes)
  - `cmp` returned 0 for both ISO pairs; the two clean-tree build manifests were identical and record `output_iso_checks_passed: 111`, `payload_and_injection_checks_passed: 86`, `package_pool_all_entries_verified: true`, `dists_trixie_content_verified: true`.
- The pre-rework T8 ISO (`b2bd8d62…a4244`, squashfs `87eb98aa…21e3`) was the T9 test subject; this rework rebuilds from the committed T5/T6/T7 rework sources plus the T8 live DHCP fix and has a new checksum.
- During verification, an intermediate `--allow-dirty` trial build was rejected and never published (its squashfs/ISO checksums differed from the clean reference due to transient WSL host corruption). The final clean builds use the committed tree; the manifest records the clean source state. See the T8 rework handoff/artifacts for the final clean-build logs, checksums and comparison output.

**Environment note:** this WSL host exhibited heavy transient corruption during the T8 rework (official ISO copies and build artifacts drifted between reads, individual zstd/squashfs outputs were corrupted, and the Debian-PWE VHDX was moved to `L:\wslDebian-PWE` after Windows `C:` filled). Builds therefore use a freshly verified official ISO on a native ext4 workspace, `iso/build-wifi-iso.sh`'s full content/repack validation, and a retry with fresh work directories (after `wsl --shutdown` when host corruption is suspected). The build now verifies every `/proxmox/packages` entry and the pinned `dists/trixie` content in the official tree, updated tree and output ISO, so a corrupted base package (such as the previously observed corrupted `/proxmox/packages/librrd8t64_1.7.2-4.2+pve5_amd64.deb`) fails closed before publishing; a rebuild whose output ISO checksum differs from the recorded bit-identical reference must still be rejected and never published, and the pool/dists verifiers do not substitute for that reference comparison if host corruption is suspected. Do not bypass content verification or publish an ISO whose SHA-256 does not match the recorded values; always run `sha256sum -c SHA256SUMS` before use.

---

## 8. Verification commands

After a build:

```bash
OUT=/var/tmp/pwe-t8-build/out
ISO=$OUT/proxmox-ve_9.3-1-pwe1-amd64.iso
cd "$OUT" && sha256sum -c SHA256SUMS

# Volume metadata / boot entries / hybrid layout
xorriso -indev "$ISO" -pvd_info
xorriso -indev "$ISO" -report_el_torito plain
xorriso -indev "$ISO" -report_system_area plain
blkid -p -o value -s LABEL "$ISO"   # PVE
blkid -p -o value -s UUID  "$ISO"   # 2026-11-25-12-34-37-00

# Embedded squashfs checksum (extract to scratch outside repo)
xorriso -osirrox on -indev "$ISO" -extract /pve-installer.squashfs /tmp/pve-installer.squashfs
sha256sum /tmp/pve-installer.squashfs   # matches manifest .squashfs.sha256

# Manifest essentials
jq '{pve:.proxmox.version,kernel:.proxmox.kernel.release,driver:.driver.upstream_version,
     regdb:.firmware.regulatory_database.version,mods:.modifications,
     sha256:.output.iso_sha256,verification:.verification}' \
   "$OUT/proxmox-ve_9.3-1-pwe1-amd64.iso.manifest.json"
```

Expected build log checks: payload verification `86` passed/`0` failed; output ISO validation `111` passed/`0` failed; `repacked_squashfs_content_verified`, `package_pool_all_entries_verified` and `dists_trixie_content_verified` true; `proxmox-ve_9.3-1-pwe1-amd64.iso: OK` from `sha256sum -c`.

Component tests:

```bash
bash tests/run-component-tests.sh
```

T8-specific fail-closed tests (42 checks) cover CLI errors, missing/malformed/mismatched driver manifest fields (kernel/driver/package/package count), unsafe/ignored workspace and output paths, missing/wrong-size/wrong-SHA-256 official ISO, and no side effects after failed preflight. The suite also sources the verifier helpers (without running main) and exercises synthetic package-pool and `dists/trixie` fixtures: valid fixtures pass; size/SHA-256 mismatches, missing/symlinked package files, malformed or unsafe index entries, count drift, unindexed `.deb` files, wrong/unexpected symlink targets, Release SHA/pin mismatches and unsafe Release paths fail closed:

```bash
bash iso/tests/test-build-wifi-iso.sh
```

Live-boot pre-GUI DHCP fix tests (42 checks): patch applies cleanly to the stock `unconfigured.sh` DHCP context, injection fails closed on non-stock/partial/duplicate content and is idempotent, and functional tests run the patched DHCP block against a fake sysfs: wired Ethernet links probed only (wireless, hwsim/non-Ethernet and loopback excluded), explicit VLAN links preserved, `timeout 30` wrapper, and DHCP failure non-fatal without tripping the ERR trap:

```bash
bash iso/tests/test-unconfigured-dhcp.sh
```

---

## 9. Handoff and open items

- **T9 (tester):** re-run QEMU BIOS/UEFI boot, installer flow and installed-system checks on the rework ISO (`39570a85…d71b`, byte-identical to the prior rework reference and rebuilt/verified cleanly from `e1beb24…` with 111/111 output checks including all 561 pool and 327 dists entries): confirm F1/F2/F3/F4 fixes and that F5 is resolved (with hwsim loaded and no Ethernet DHCP, `unconfigured.sh` must skip wireless interfaces, reach the installer GUI, and `dhclient -v` must not abort on `hwsim0` or stall on `wlan0`; a bounded 30 s wait applies if only an unplugged Ethernet NIC is present). T8 validated the boot configuration structurally and by hash-preserving all signed boot files; it did not execute a QEMU boot.
- **T10 (tester/hardware):** boot on Macmini7,1, verify BCM4360 `wl` load, scan/WPA2, persistent Wi-Fi, web UI, guest NAT/DHCP, and confirm the live pre-GUI DHCP fix reaches the installer GUI on Wi-Fi-only hardware. Secure Boot lockdown rejects unsigned `wl.ko`; disable Secure Boot or sign/MOK-enroll the module (T3/T4 caveat).
- **Live-boot DHCP modification:** the only stock live script modified by T8 is `/usr/sbin/unconfigured.sh`. `setup_live_wired_links()` selects ARPHRD_ETHER interfaces without `wireless`/`phy80211`, explicit `proxmox-vlan=` links remain unchanged, `dhclient -v` runs under `timeout 30`, and failure/timeout logs and continues. Stock SHA-256 is pinned in `iso/inject-live-dhcp.sh`; unexpected or partially patched content fails closed.
- **Package-pool/dists integrity (T8 rework):** the build verifies every `/proxmox/packages` entry against its `Packages` stanza (554 official, 561 after target injection) and `/dists/trixie` against the pinned `Release` + `Packages` hashes (327 entries) in the official tree, updated tree and published ISO, failing closed on size/SHA-256/count/path/symlink mismatches. The manifest records `verification.package_pool_all_entries_verified` and `verification.dists_trixie_content_verified`; `iso/tests/test-build-wifi-iso.sh` covers the verifier fail-closed fixtures (42 checks).
- **Licensing (reviewer):** ISO contains proprietary Broadcom code. Do not publish the ISO or `wl.ko`/`.deb` without explicit user/legal approval. Build outputs are gitignored and must not be committed.
- **Kernel updates:** `wl.ko` and the target package are pinned to `7.0.14-30-pve`; kernel upgrades orphan the driver until rebuilt against matching headers.
- **Official ISO source integrity:** always verify `cc4fc97b…50bd36`; the T3 copy `~/pwe-build/t3-iso/iso-fresh-copy.iso` was verified for T8. (The `/mnt/g/pwe-t2` backup copy had drifted by the end of T8 and must not be trusted without re-downloading/verifying.)
- **Linux Mint host:** still unreachable in this session; validation used WSL2 Debian 13.5 and `debian-13.5.tsv`. On Mint, run `bootstrap-build-env.sh` with `ubuntu-24.04.tsv` and `check-build-env.sh` before building.
