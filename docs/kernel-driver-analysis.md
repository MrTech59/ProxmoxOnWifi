# Kernel & Driver Analysis — BCM4360 on Proxmox VE 9.3

**Date:** 2026-11-26 · Companion to `compatibility-audit.md`

## 1. Target kernel facts (verified on ISO)

| Property | Value |
|---|---|
| Package | `proxmox-kernel-7.0.14-30-pve` (+ `-signed` variant on ISO) |
| Kernel release | 7.0.14-30-pve, x86_64 |
| Default series | 7.0; 7.3 opt-in (per Release.txt, not on ISO) |
| Wireless config | `CFG80211=m`, `MAC80211=m`, `RFKILL=y`, `WIRELESS_EXT=y`, `CFG80211_CRDA_SUPPORT=y`, `CFG80211_REQUIRE_SIGNED_REGDB=y` |
| Broadcom in-tree | `BRCMFMAC=m` (+PCIE/SDIO/USB), `B43=m`, `B43LEGACY=m`, `BCMA=m`, `SSB=m`, `BRCMSMAC=m` |
| Module signing | `CONFIG_MODULE_SIG=y`, `SIG_ALL=y`, SHA-512; **`SIG_FORCE` unset** → unsigned modules permitted (Secure Boot aside) |
| Module compression | zstd |
| `wl` config | none — out-of-tree |

Module trees for all in-tree wireless drivers ship in the installer squashfs at `/usr/lib/modules/7.0.14-30-pve/`.

## 2. Driver candidates for BCM4360 (`14e4:43a0` rev 03)

| Driver | Package/source | Verdict |
|---|---|---|
| `b43` | in-kernel | **FAIL** — `FOUND UNSUPPORTED PHY (Analog 12, Type 11 (AC), Revision 1)` on rev-03 AC silicon |
| `brcmfmac` | in-kernel + linux-firmware | **FAIL** — `43a0` absent from chip table; no `brcmfmac4360*` firmware exists in linux-firmware |
| `wl` (broadcom-sta) | `broadcom-sta-dkms` (Debian non-free) | **ONLY VIABLE OPTION** — explicit `43a0` modalias |
| `bcm4360` / `bcm4360_open` | github.com/xZinio/bcm4360 (DKMS) | Research alternative; GPLv2 wrapper, still embeds Broadcom microcode; tested kernel 7.2 on Arch; immature (created 2026-09, v1.2.2) |
| `broadcom-sta` patched forks | e.g. Nurozen/broadcom-sta-6.17 | Useful patch reference; based on Ubuntu packaging |

## 3. `wl` build compatibility vs kernel 7.0

### Timeline of breakage (all for upstream 6.30.223.271, unchanged since ~2016)

| Kernel | Failure | Fix |
|---|---|---|
| ≤ 6.14 | builds clean | — |
| 6.15 | `EXTRA_CFLAGS` removed → `typedefs.h` not found; `del_timer` removed | `ccflags-y`; `timer_delete` (Debian/Ubuntu patches 38–40) |
| 6.16 | `from_timer` removed → `timer_container_of` | patch 41 |
| 6.17 | `set_wiphy_params`/`set_tx_power`/`get_tx_power` gained `radio_idx`; misc | patches 42–43 |
| **7.0** | link-stage failure (`44-build-dirty-fix-for-the-linking.patch`, LP#2161038) | Ubuntu `6.30.223.271-23ubuntu1.3`, released 2026-09-02, **verified on 7.0.0-30-generic** |

### Debian package state (trixie)

- `broadcom-sta-dkms` trixie = `6.30.223.271-26` → known FTBFS on 6.15 (bug #1106546); predates 7.0 fix.
- trixie-backports = `-29~bpo13+2` (2026-06) → includes ≤6.17 fixes; **7.0 fix (Aug 2026) not confirmed — assume absent**.
- sid = `-30`/`-32` (Jun/Aug 2026) → `-32` plausibly carries the 7.0 fix; verify before use.
- Debian bug #1098706: out-of-tree module builds need `pahole`/`dwarves` on Debian — install `dwarves` alongside.

### PVE-specific build requirements

```
apt install proxmox-default-headers   # → proxmox-headers-7.0 (tracks series)
apt install dkms build-essential dwarves bc gcc make
apt install broadcom-sta-dkms         # from non-free
```

- Headers come from the PVE repo, **not** the ISO.
- PVE kernels are Ubuntu-source-derived with PVE patches + built-in ZFS; the Ubuntu-verified 7.0 patch set is the best available reference, but a clean build on `proxmox-headers-7.0` is **unproven — gate item #1**.
- `wl` will taint the kernel (proprietary module) — expected, cosmetic.

### Runtime warnings to expect

- `Unpatched return thunk` warning per boot (retbleed mitigation vs old Broadcom core) — seen on 6.17, harmless.
- Debian #1099014/#1100832: `memcpy` field-spanning warnings and crashes reported on 6.12 — monitor on 7.0; not seen as blockers elsewhere.

## 4. Build-dependency checklist

| Need | Package | On ISO? |
|---|---|---|
| Kernel headers | `proxmox-default-headers` → `proxmox-headers-7.0` | No (post-install repo) |
| DKMS | `dkms` | No |
| Toolchain | `build-essential`, `bc`, `gcc`, `make`, `bison`, `flex`, `dwarves` | Partially (binutils/gcc in installer env; target needs install) |
| Driver source | `broadcom-sta-dkms` (non-free) or `-source` | No |
| Userspace supplicant | `wpasupplicant` or `iwd` | No |
| Wireless tools | `iw`, `wireless-tools` (optional), `rfkill` | No |

## 5. Recommended driver installation method

**Primary:** Debian `broadcom-sta-dkms` from `non-free` (add component to `debian.sources`), pinned to a version verified to build on 7.0 (target: sid `-32` or backport the Ubuntu/Debian 7.0 patch onto trixie `-29`). Build once on the real node before imaging anything.

**Fallback research track:** evaluate `xZinio/bcm4360` (`bcm4360` wl-derived default; `bcm4360_open` blob-free variant) — actively maintained, tested on kernel 7.2, but immature and still ships Broadcom microcode. Do not adopt without hardware validation.

**Do not:** ship prebuilt `wl.ko` or Broadcom blobs in the ISO (licensing + per-kernel ABI).

## 6. Gate items before implementation

1. **G1** — `dkms install broadcom-sta/<ver>` succeeds against `proxmox-headers-7.0.14-30` on real hardware or a PVE 9.3 VM with the card passed through. *Blocks everything.*
2. **G2** — Identify exact Debian/Ubuntu patch level that builds on 7.0 and whether it lands in trixie-backports.
3. **G3** — Confirm `wl` associates and passes traffic on kernel 7.0.14-30-pve (not just builds).
4. **G4** — Confirm Secure Boot posture on Mac mini (PVE signed kernel helps; DKMS module signing path needed if SB enabled).
