# Proxmox Wi-Fi Edition

An experimental project to add Wi-Fi installation and host-networking support for the **Apple Mac mini (Late 2014, Macmini7,1)** running Proxmox VE.

The initial hardware target is the Mac mini's **Broadcom BCM4360** wireless adapter. The goal is to make it possible to install and manage Proxmox VE on this machine using Wi-Fi when an Ethernet connection is unavailable.

> **Project status: Early development / research.** This is not an official Proxmox project or a supported Proxmox VE distribution. Compatibility, installer integration, and upgrade behaviour are still being investigated. Do not use experimental images on systems containing data you cannot afford to lose.

## Goals

- Detect the target Mac mini hardware reliably during installation.
- Investigate and integrate the appropriate Broadcom BCM4360 driver and firmware where licensing and distribution requirements permit.
- Provide an installer workflow for selecting a wireless network and entering its credentials.
- Configure Wi-Fi so that host networking remains available after installation and reboot.
- Preserve Ethernet installation and networking as a fallback.
- Keep the build reproducible, documented, and verifiable.
- Track compatibility against the latest stable Proxmox VE release, verifying the actual release and ISO before each build.

## Target hardware

| Component | Initial target |
|---|---|
| Computer | Apple Mac mini (Late 2014) |
| Model identifier | Macmini7,1 |
| Wireless chipset | Broadcom BCM4360 |
| Wireless interface | To be detected and verified on the target system |
| Proxmox VE | Latest stable release, selected and recorded at build time |

Other Mac models and wireless chipsets are outside the initial support scope.

## Important networking notes

A Wi-Fi client interface does not behave exactly like a wired Ethernet interface. In particular, ordinary Wi-Fi client mode generally cannot be used as a transparent Linux bridge for virtual machines in the same way as Ethernet.

The project will therefore distinguish between:

- **Host connectivity:** connecting the Proxmox host to a wireless network for management and internet access.
- **Guest connectivity:** a separately designed routed or NAT-based approach where required.

A wired Ethernet connection remains the recommended option for clusters, high-availability deployments, and workloads that require conventional bridged networking.

## Development approach

The implementation will be developed and tested in stages:

1. **Baseline and hardware audit** — record the official Proxmox VE release, inspect its installer and kernel, and identify the Mac mini's exact PCI and wireless hardware.
2. **Build environment** — create documented build and verification scripts on the Linux development machine.
3. **Driver compatibility** — determine a maintainable, legally distributable way to support the BCM4360 on the selected Proxmox kernel.
4. **Installer integration** — design and implement wireless detection, network selection, credential handling, and connection setup.
5. **Installed-system persistence** — verify that wireless networking survives installation, reboot, and normal network service operation.
6. **Hardware testing** — test installation and recovery on the actual Mac mini, retaining an Ethernet fallback.
7. **Release preparation** — publish reproducible build instructions, checksums, known limitations, and test results.

No specific driver packaging method or installer patch is considered final until it has been checked against the selected official ISO and kernel.

## Repository layout

```text
.
├── build/          # Toolchain bootstrap/check, pinned versions, ISO build pipeline
├── bundle/         # Offline host-bundle builder + install.sh zip (stock Proxmox over Ethernet -> Wi-Fi)
├── drivers/        # Broadcom wl build/packaging scripts and driver manifest
├── installer/      # Wi-Fi installer stage, Proxmox frontend patches
├── host-net/       # Persistent host wireless configuration and boot recovery
├── guest-net/      # Routed/NAT networking for VMs and containers
├── iso/            # Payload injection and ISO repackaging helpers (ignored outputs)
├── scripts/        # Read-only Mac mini hardware audit
├── tests/          # Component test runner; integration/hardware tests as added
└── docs/           # Environment, git audit, design/research notes, risk register
```

Conventions:

- Component directories are self-contained: `bin/`, `lib/`, `templates/`, `patches/` and `tests/` stay next to the component they belong to.
- Large payloads and build outputs never enter Git: `*.iso`, `*.deb`, `*.ko`, extracted ISO trees, logs and scratch directories are ignored. Keep ISO work outside the checkout or in ignored paths.
- Shell scripts and templates are normalized to LF via `.gitattributes`; executable helpers carry `+x` in Git.
- Documentation for each area is linked from `docs/README.md`; environment and baseline details are in `docs/environment.md` and `docs/git-baseline-audit.md`.

## Safety and data

- Back up all important data before installing or testing an image.
- Testing may require erasing the Mac mini's internal storage. No disk-wipe or installation step should be run without confirming the target disk and backing up its contents.
- Keep a known-good official Proxmox VE installer available for recovery.
- Never publish Wi-Fi passwords, private keys, tokens, or other credentials in this repository or in build logs.

## Build environment

The toolchain is pinned per distribution in `build/versions/` and validated by an idempotent checker:

```bash
# On Debian 13 (trixie) — verified in WSL2; see docs/environment.md
sudo ./build/bootstrap-build-env.sh
./build/check-build-env.sh

# Linux Mint 22.x / Ubuntu 24.04 (noble) uses the ubuntu-24.04 lock
# Run the same two commands on the Mint desktop to verify that host.

# Run the component test suites (mocked, no hardware required)
bash tests/run-component-tests.sh
```

`docs/environment.md` records the audited host/WSL facts, installed and missing dependencies, exact install commands and verification output. The Linux Mint 22.3 desktop was not reachable from the T1 session; that limitation and the exact commands to close it out are documented there.

The end-to-end single-ISO build entry point is `build/build-wifi-iso.sh` (T8). From a clean checkout, verified official Proxmox VE 9.3-1 ISO and pinned toolchain it rebuilds the T4 payload from current sources, injects the T4-T7 live/target changes plus the live-boot pre-GUI DHCP fix in `unconfigured.sh` (wired Ethernet links only, bounded 30 s, non-fatal so Wi-Fi-only hosts reach the installer GUI), repacks `pve-installer.squashfs` deterministically, repacks one hybrid BIOS+UEFI ISO with preserved boot entries/volume metadata, validates boot configuration and payloads, and emits the ISO, `SHA256SUMS` and a deterministic build manifest. See `docs/iso-build.md` for prerequisites, the documented one-command build, expected outputs, reproducibility evidence and verification commands. No public release ISO is published yet (and any ISO containing the proprietary Broadcom driver is subject to the licensing constraints below). Component documentation: `docs/wifi-payload-integration.md` (T4 payload build, live/target injection and verification), `docs/wifi-installer.md` (T5 graphical Wi-Fi stage), `docs/wifi-host-networking.md` (T6 persistent host Wi-Fi networking), `docs/wifi-guest-networking.md` (T7 routed/NAT guest networking), and `docs/wifi-driver.md` (T3 driver/firmware manifest).

Driver licensing: Broadcom `wl` is proprietary. Do not commit compiled `wl.ko`/`.deb` binaries or publish an ISO containing them without legal review; see `docs/risk-register.md`.

To rebuild the full offline host bundle locally from official Debian/Proxmox sources (no binaries in Git): `bash bundle/build-locally.sh` — see `bundle/README.md`. The front door asks **Proxmox VE** or **normal Linux distro** before any validation/download/cache write; pass `--target proxmox|distro` or `PWE_TARGET` for automation (non-interactive default remains `proxmox`). The Proxmox workflow validates pinned URLs against official hosts (`deb.debian.org`, `security.debian.org`, `download.proxmox.com`), fetches and builds the non-free Broadcom package locally, and writes the git-ignored zip to `dist/`. The Phase 3 normal-distro workflow (Tier 1 Debian/Ubuntu, run on the target host) builds a per-kernel `wl.ko`/driver `.deb`, downloads the offline runtime `.deb` closure from configured distro APT sources, and emits an offline bundle with NetworkManager/netplan/ifupdown persistence adapters and installer; see `docs/normal-distro-mode.md`. On Windows, `bundle\build-locally.cmd` (or `bundle\build-locally.ps1`) prompts in PowerShell before probing WSL2 Debian 13, auto-installs missing build packages for the Proxmox mode and translates Windows paths; normal-distro builds run on the target Linux host. Native Windows still cannot compile the Linux kernel module.

## Contributing and issue reports

Early contributions should focus on reproducible hardware information, compatibility findings, and clearly documented test results. Please include the exact Proxmox VE release, installer image checksum, kernel version, Mac model identifier, and relevant hardware IDs when reporting a problem. Remove personal information and network credentials from logs.

## Disclaimer

Proxmox Wi-Fi Edition is an independent community project. It is not affiliated with, endorsed by, or supported by Proxmox Server Solutions GmbH or Apple Inc. Proxmox VE and related trademarks belong to their respective owners. Any third-party driver remains subject to its own licence and distribution terms.
