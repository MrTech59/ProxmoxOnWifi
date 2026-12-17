# docs — environment, audit, design and compatibility notes

| Document | Contents |
|---|---|
| `environment.md` | Build-environment audit (host, Linux/WSL fallback, Mint status), dependency inventory, exact bootstrap/check commands, disk headroom and tool version pinning. |
| `iso-architecture.md` | Official Proxmox VE 9.3-1 ISO verification (SHA-256/OpenPGP), BIOS/UEFI boot chain, kernel/initramfs, live installer squashfs, installer networking flow, target packaging/persistence hooks and safe Wi-Fi integration points. |
| `git-baseline-audit.md` | Git state before/after the restart baseline, branch/history inventory, deleted-tracked-file recovery and reusable-versus-discarded artifact decisions. |
| `wifi-driver.md` | T3 authoritative driver/kernel/firmware/userspace manifest: BCM4360 wl source, Debian patches, reproducible build and package evidence, exact live/target package closure, autoload/blacklist rules, licenses/redistribution status and live/installed verification checklist. Machine-readable companion: `drivers/wifi-driver-manifest.json`. |
| `wifi-payload-integration.md` | T4 payload integration: manifest-driven payload build, live `pve-installer.squashfs` injection (wl.ko, tools, libraries, wireless-regdb, hook + env), minimal `Install.pm` hook, target `/proxmox/packages` + `Packages` injection, installed-system hook semantics, initramfs policy, exact build/verify commands and WSL Debian 13.5 evidence. |
| `wifi-installer.md` | T5 graphical Wi-Fi installer stage: conditional `wifi` step before `ipconf`, `WiFi.pm` GTK flow (detect/scan/SSID/WPA2/retry/Ethernet fallback), credential handling, Config/RunEnv handoff to the stock network page, `iso/inject-wifi-installer.sh` injection, exact commands, test evidence (backend 69/0, GUI/backend 120 checks, inject 28/0) and T6 persistence boundary. |
| `wifi-host-networking.md` | T6 persistent host Wi-Fi networking: installer target-hook integration (`pwe-wifi-payload-apply.sh` → host-net apply), PVE `vmbr0`-over-Wi-Fi rewrite and interface/stock-pin reconciliation, DHCP/static/DNS behavior, mode-0600 WPA2 credential storage, drop-in/unit/dhclient templates, boot reconnect/recovery/verify service ordering, Ethernet fallback and manual recovery commands, `iso/inject-hostnet-live.sh`, exact commands and WSL evidence. |
| `compatibility-audit.md` | Proxmox VE 9.3 compatibility findings from official ISO inspection (background research). |
| `kernel-driver-analysis.md` | Kernel/module analysis and driver alternatives for BCM4360 (background research). |
| `installer-integration-design.md` | Stock installer architecture, gap analysis, integration design and field-validated recipe. |
| `networking-design.md` | Host Wi-Fi uplink and routed/NAT guest topology; why Wi-Fi cannot be bridged. |
| `risk-register.md` | Project risks, including driver licensing/redistribution constraints. |

The T3 restart supersedes the earlier carried-forward `wl-driver.md` (removed): the authoritative driver manifest is `wifi-driver.md` plus `drivers/wifi-driver-manifest.json`. Other research documents from the earlier `origin/research/proxmox-9.3-compatibility` branch remain reference material; architecture claims are re-verified against the selected official ISO in the ISO investigation milestone.
