# Risk Register — Proxmox Wi-Fi Edition

**Date:** 2026-11-26 · Severity: 🔴 blocker / 🟠 high / 🟡 medium / 🟢 low

| # | Risk | Sev | Likelihood | Impact | Mitigation |
|---|---|---|---|---|---|
| R1 | `wl` fails to build against `proxmox-kernel-7.0.14-30-pve` headers (PVE patches/config differ from Ubuntu 7.0.0-30 where the fix is verified) | 🔴 | Medium | Project cannot proceed | Gate item G1: build test on real PVE 9.3 node first; keep `proxmox-kernel-7.3` opt-in as fallback track |
| R2 | Debian trixie `broadcom-sta` package lacks the kernel-7.0 fix (trixie `-26`, backports `-29` predate Aug-2026 upstream fix) | 🟠 | High | FTBFS on install | Pin sid `-32`+ or cherry-pick `44-build-dirty-fix-for-the-linking.patch` + 6.15–6.17 series onto trixie version; track trixie-backports updates |
| R3 | `wl` runtime instability on kernel 7.0 (crash/warning history on 6.12: Debian #1099014, #1100832) | 🟠 | Medium | Intermittent Wi-Fi loss, kernel taint/oops | Field-test soak on target; document rollback to Ethernet; keep kernel pinned if a bad release ships |
| R4 | **Licensing**: `wl` is Broadcom proprietary (`non-free`). Bundling `wl.ko`, Broadcom microcode/firmware blobs, or the driver inside a redistributed ISO likely violates Broadcom terms; Debian's archive rights do not automatically extend to third-party ISOs | 🔴 | High (if attempted) | Legal exposure, DMCA-style takedown | **Do not ship proprietary binaries.** Ship only: (a) scripts that `apt install broadcom-sta-dkms` post-install from Debian non-free; (b) documentation. Any ISO-bundled approach needs explicit legal review |
| R5 | Secure Boot on Mac mini rejects unsigned DKMS `wl.ko` | 🟡 | Medium | Module won't load | PVE ships signed kernel + `proxmox-secure-boot-support`; either enroll MOK/shim signing for DKMS or disable SB on this node (document trade-off). Verify Mac mini SB state early |
| R6 | Wi-Fi-only install has no fallback if driver fails mid-install | 🟠 | Medium | Bricked/unreachable install | Always require/offer Ethernet fallback path; installer must not hard-require wlan; keep `proxdebug` shell + tty3 root access |
| R7 | `b43`/`bcma` bind first and confuse detection (pci device claimed, no netdev) | 🟡 | High (cosmetic) | Wrong driver conclusions | detect script + installer must check for `wlx*` netdev, not just PCI bind; blacklist `b43`/`brcmfmac`/`bcma` when `wl` is used (standard broadcom-sta practice) |
| R8 | Kernel upgrades silently break `wl` → node loses management access remotely | 🔴 | Medium-High | Remote node unreachable | unattended-upgrades hold/pin kernel on Wi-Fi-only nodes; alerting; document recovery via IPMI/SSH-from-LAN/serial; test each new `proxmox-kernel-7.0.*` before rollout |
| R9 | `bcm4360` (xZinio) alternative is immature (v1.2.2, Sept 2026, 3 stars) and still embeds Broadcom blobs | 🟡 | — | Maintenance burden, same licensing issue for blobs | Research track only; do not adopt as primary |
| R10 | Wi-Fi client mode can't bridge → guests need NAT/routed design; users may expect bridged VMs | 🟡 | High (expectation gap) | Support burden, broken VM networking | Document clearly in README/docs; installer could warn when mgmt NIC is wireless |
| R11 | Hidden SSID / enterprise WPA (802.1X) unsupported by simple wpa-ssid/wpa-psk flow | 🟡 | Medium | Some networks unreachable | Support PSK + hidden flag; document 802.1X as manual wpa_supplicant config; iwd covers EAP if needed |
| R12 | ISO squashfs rebuild introduces drift vs official image (hashes, signatures, secure-boot chain) | 🟠 | Medium | Broken boot, unsigned components | Reproducible build script; verify checksums; keep `proxmox-ve_9.3-1.iso` pristine as base; document every added .deb |
| R13 | Mac mini firmware/EFI quirks (Apple SMBIOS, `applespi`, SMC) unrelated to Wi-Fi but affect install | 🟢 | Low | Install friction | Out of scope; note for hardware-testing phase; Ethernet fallback covers it |
| R14 | Credential leakage via logs/answer files/git | 🟠 | Low | Security incident | No PSKs in repo/logs; masked inputs; 0600 configs; HTTPS answer channel (existing `proxmox-fetch-answer` cert pinning) |

## Top risks to resolve first

1. **R1+R2** — prove `wl` builds on the actual PVE 9.3 kernel (G1/G2). Everything else is secondary.
2. **R4** — decide distribution model *now*: recommended = post-install `apt` from Debian non-free + optional config scripts; ISO bundling only after legal review.
3. **R8** — design the kernel-update safety story before Wi-Fi-only installs are advertised.
