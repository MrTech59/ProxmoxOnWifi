# broadcom-wl source patches

These patches are applied only to the **normal Linux distro** build workflow.
The Proxmox VE pinned workflow (`drivers/broadcom-wl/build-wl.sh`) continues to
use the untouched official Debian source package and its pinned `wl.ko`/`.deb`
hashes.

## `normal-distro-kernel-7.3-strscpy.patch`

Linux 7.3 removed the `strncpy()` declaration/export from the kernel API. The
Debian `broadcom-sta` source (`6.30.223.271-30~bpo13+1`, 46 Debian patches
through Linux 7.1) still calls `strncpy()`, so Fedora 45 and Arch rolling
(7.3.x headers) fail with implicit `strncpy` declarations. This patch replaces
those calls with `strscpy()` and keeps the existing buffer-size bounds.

Verified against official headers on:

- Debian 13 (`6.12.122+deb13-amd64`)
- Ubuntu 24.04 LTS (`6.8.0-151-generic`)
- Ubuntu 26.04 LTS (`7.0.0-38-generic`)
- Fedora 45 (`7.3.9-300.fc45.x86_64`)
- Arch Linux rolling (`7.3.9-arch1-1`)

All five compile with the patch applied; module metadata checks pass. See
`docs/normal-distro-feasibility.md` for the Phase 2 feasibility matrix and
evidence. The source diff is our compatibility change; Broadcom's driver and
embedded firmware remain proprietary (`MIXED/Proprietary`) and no compiled
artifacts are stored here.
