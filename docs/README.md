# docs — environment, audit, design and compatibility notes

| Document | Contents |
|---|---|
| `environment.md` | Build-environment audit (host, Linux/WSL fallback, Mint status), dependency inventory, exact bootstrap/check commands, disk headroom and tool version pinning. |
| `iso-architecture.md` | Official Proxmox VE 9.3-1 ISO verification (SHA-256/OpenPGP), BIOS/UEFI boot chain, kernel/initramfs, live installer squashfs, installer networking flow, target packaging/persistence hooks and safe Wi-Fi integration points. |
| `git-baseline-audit.md` | Git state before/after the restart baseline, branch/history inventory, deleted-tracked-file recovery and reusable-versus-discarded artifact decisions. |
| `wl-driver.md` | Broadcom `wl` driver facts, kernel compatibility patches, build evidence, package layout and injection steps. |
| `compatibility-audit.md` | Proxmox VE 9.3 compatibility findings from official ISO inspection. |
| `kernel-driver-analysis.md` | Kernel/module analysis and driver alternatives for BCM4360. |
| `installer-integration-design.md` | Stock installer architecture, gap analysis, integration design and field-validated recipe. |
| `networking-design.md` | Host Wi-Fi uplink and routed/NAT guest topology; why Wi-Fi cannot be bridged. |
| `risk-register.md` | Project risks, including driver licensing/redistribution constraints. |

Research documents from the earlier `origin/research/proxmox-9.3-compatibility` branch are carried forward here as reference; architecture claims are re-verified against the selected official ISO in the ISO investigation milestone. The stale `environment-audit-2026-12-16.md` from that branch is superseded by `environment.md`.
