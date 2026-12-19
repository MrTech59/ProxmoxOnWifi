# Normal Linux distro Wi-Fi feasibility (Phase 2 spike)

Date: 2026-12-19

Phase 2 checks whether the pinned Debian non-free Broadcom `broadcom-sta`
source (`6.30.223.271-30~bpo13+1`, 46 Debian patches through Linux 7.1) can be
compiled as `wl.ko` against official kernel headers for candidate normal Linux
distros, using only official source hosts. It is a compile/metadata feasibility
spike, not the Phase 3 distro workflow and not a hardware/load test.

## Method

For each target:

1. Downloaded official kernel headers from the distro's official archive/mirror
   and official `broadcom-sta-dkms` source package from Debian non-free
   (`https://deb.debian.org` / `https://security.debian.org`).
2. Verified source package SHA-256
   `9ec80b5bbd82dfa3bfc4babdeb5af99b1bbe29902a67547bbaf3c25b4b973a05`
   (matches `drivers/wifi-driver-manifest.json`).
3. Copied the extracted source tree cleanly into a scratch directory, used
   `make KBUILD_DIR=<headers-dir> -j"$(nproc)"` with the target-appropriate
   compiler, and captured the full build log.
4. Verified every produced `wl.ko` with `modinfo` and `nm`:
   - `vermagic` matches the target kernel release
   - `depends` includes `cfg80211`
   - `alias` includes `pci:v*d*sv*sd*bc02sc80i*`
   - `license` is `MIXED/Proprietary`
   - `nm -u wl.ko` has no `request_firmware` reference
   - build log ends with 0 errors and reports warnings

All scratch artifacts and logs were kept outside Git (`/var/tmp`, git-ignored
`work/`); no compiled binaries are committed.

## Official sources tested

| Target | Official headers source | Header package version(s) | Header package SHA-256 |
|---|---|---|---|
| Debian 13.5 (trixie) | `https://security.debian.org/debian-security trixie-security/main` | `linux-headers-6.12.122+deb13-amd64_6.12.122-1_amd64.deb`, `linux-headers-6.12.122+deb13-common_6.12.122-1_all.deb`, `linux-kbuild-6.12.122+deb13_6.12.122-1_amd64.deb` | `15798f35…8022aa`, `029b736e…353a6c`, `50fab65b…b7335de` |
| Ubuntu 24.04.4 LTS (noble) | `http://archive.ubuntu.com/ubuntu noble-updates/main` | `linux-headers-6.8.0-151-generic_6.8.0-151.151_amd64.deb`, `linux-headers-6.8.0-151_6.8.0-151.151_all.deb` | `9ea6b5f0…c03faf2`, `46aac284…d6bd44` |
| Ubuntu 26.04.1 LTS (resolute) | `http://archive.ubuntu.com/ubuntu resolute-updates/main` | `linux-headers-7.0.0-38-generic_7.0.0-38.38_amd64.deb`, `linux-headers-7.0.0-38_7.0.0-38.38_all.deb` | `2ab2f834…e935d85`, `04518f8b…e1508e6` |
| Fedora Linux 45 | `https://dl.fedoraproject.org/pub/fedora/linux/updates/45/Everything/x86_64/Packages/k/` | `kernel-devel-7.3.9-300.fc45.x86_64.rpm`, `kernel-headers-7.3.3-300.fc45.x86_64.rpm` | `13169f6f…481e09`, `d9c0f217…07646` |
| Arch Linux rolling | `https://geo.mirror.pkgbuild.com/core/os/x86_64/` | `linux-headers-7.3.9.arch1-1-x86_64.pkg.tar.zst` | `4b775148…59e83` |
| Proxmox VE 9.3-1 control | `https://download.proxmox.com/debian/dists/trixie/pve-no-subscription/binary-amd64/` | `proxmox-headers-7.0.14-30-pve_7.0.14-30_amd64.deb` (existing pinned workflow) | `1ef90c57…f7238` |

Source package: `broadcom-sta-dkms_6.30.223.271-30~bpo13+1_amd64.deb` from
Debian non-free, SHA-256
`9ec80b5bbd82dfa3bfc4babdeb5af99b1bbe29902a67547bbaf3c25b4b973a05`.

## Build matrix

Compiler versions are the actual compilers used in the test environments:
Debian 13 WSL (GCC 14.2.0-19), Ubuntu 24.04 WSL (GCC 14.2.0-19), Ubuntu 26.04
WSL (GCC 15.2.0-16ubuntu1), Arch WSL (GCC 16.2.1, GNU Make 4.4.1, pahole 1.32).
Fedora 45 and Arch headers were both compiled with Arch's official GCC 16.2.1
because the Fedora WSL image was not available; GCC 15 failed on the kernel's
`counted_by` attribute in `include/linux/sched/topology.h` before reaching the
driver source, so GCC 16 is required for 7.3 headers. Arch also needs `pahole`
for the `BTF [M] wl.ko` final stage (`CONFIG_DEBUG_INFO_BTF`).

| Target kernel | Compiler | Unpatched source | Patched source | `wl.ko` SHA-256 (patched) | Size | Warnings/errors | Vermagic |
|---|---|---|---|---|---|---|---|
| `6.12.122+deb13-amd64` (Debian 13) | GCC 14.2.0-19 | **PASS** (hash `a1a24c74…bbd92`, 9,881,944 B, 2 warnings) | **PASS** | `c754cb27a31ccc92506b03af7d8a3f699a7849ec0f237df98e64b99c07d0c680` | 9,881,760 B | 2 / 0 | `6.12.122+deb13-amd64 SMP preempt mod_unload modversions` |
| `6.8.0-151-generic` (Ubuntu 24.04) | GCC 14.2.0-19 | **PASS** (hash `29920125…ff274`, 9,509,192 B, 3 warnings) | **PASS** | `d4f698abd4838ca86b1e4b0adf129894fa837d10735f2ac88b71428a03cdf824` | 9,509,352 B | 3 / 0 | `6.8.0-151-generic SMP preempt mod_unload modversions` |
| `7.0.0-38-generic` (Ubuntu 26.04) | GCC 15.2.0-16ubuntu1 | **PASS** (hash `9f66bacc…e263e7`, 9,941,640 B, 4 warnings) | **PASS** | `f46a26ec7b7a443e9e57812aeebcda91d7798af0da068fec7eeb7a53e048d04b` | 9,941,688 B | 4 / 0 | `7.0.0-38-generic SMP preempt mod_unload modversions` |
| `7.3.9-300.fc45.x86_64` (Fedora 45) | GCC 16.2.1 | **FAIL** (`implicit declaration of function 'strncpy'`) | **PASS** | `04868a24d3ae5be087e8d3483938fc4e210c1f79ef6577d17cfb9aceb5d6c358` | 10,084,888 B | 2 / 0 | `7.3.9-300.fc45.x86_64 SMP preempt mod_unload` |
| `7.3.9-arch1-1` (Arch rolling) | GCC 16.2.1 + pahole 1.32 | **FAIL** (`implicit declaration of function 'strncpy'`) | **PASS** | `1c6b47e23466c624967cd3b20edcbd6fa8467575eb4a72e734a448f2e6050380` | 10,143,416 B | 0 / 0 | `7.3.9-arch1-1 SMP preempt mod_unload` |
| `7.0.14-30-pve` (Proxmox control) | GCC 14.2.0-19 | **PASS** (existing pinned workflow) | n/a | pinned `e7399b7a…068b0` | 9,941,312 B | 2 / 0 | `7.0.14-30-pve SMP preempt mod_unload modversions` |

All patched rows above were verified with `modinfo` (`depends: cfg80211`,
Broadcom PCI alias, `license: MIXED/Proprietary`) and `nm -u wl.ko` with no
`request_firmware` reference. `CONFIG_MODVERSIONS` is enabled in Debian/Ubuntu
headers and disabled in Fedora 45/Arch headers, hence the vermagic difference.

Unpatched Fedora/Arch failed before producing `wl.ko`: Linux 7.3 removed the
`strncpy` declaration from `include/linux/string.h` (it is no longer provided
by the kernel API). The patched source replaces the four calls in
`src/shared/linux_osl.c` and `src/wl/sys/wl_linux.c` with `strscpy`. The patch
is in `drivers/broadcom-wl/patches/normal-distro-kernel-7.3-strscpy.patch`
and was also verified to compile cleanly on Debian 13, Ubuntu 24.04, and
Ubuntu 26.04, so a normal-distro workflow can apply it uniformly without
regressing Tier 1.

## Findings and support matrix

| Tier | Target | Status | Notes |
|---|---|---|---|
| Tier 1 | Debian 13 (6.12 stable) | **Feasible** | Unpatched source compiles; official `.deb` headers/kbuild; GCC 14. |
| Tier 1 | Ubuntu 24.04 LTS (6.8) | **Feasible** | Unpatched source compiles; official Ubuntu headers; GCC 14. |
| Tier 1 | Ubuntu 26.04 LTS (7.0) | **Feasible** | Unpatched source compiles; official Ubuntu headers; GCC 15. |
| Tier 2 | Fedora 45 (7.3.9) | **Feasible with compatibility patch** | Needs `strscpy` patch + GCC 16+; official Fedora kernel-devel/kernel-headers RPMs. |
| Tier 2 | Arch rolling (7.3.9) | **Feasible with compatibility patch** | Needs `strscpy` patch + GCC 16+ + `pahole`; official Arch headers package. |
| Control | Proxmox VE 9.3-1 (7.0.14-30-pve) | **Unchanged PASS** | Existing pinned workflow remains untouched; no repository patch applied there. |

Recommended Phase 3 decisions:

- Keep the Proxmox workflow exactly on its existing pinned Debian source and
  headers; do not apply the normal-distro patch there.
- In the normal-distro workflow, apply
  `normal-distro-kernel-7.3-strscpy.patch` uniformly to the fresh source copy.
  It compiles on all five tested targets; per-build `wl.ko` hashes are recorded
  in the distro build manifest rather than pinned to Debian 13 hashes.
- Preflight normal mode: target architecture `x86_64`, headers matching the
  target kernel, GNU Make/GCC with GCC 16+ when headers are Linux 7.3+, and
  `pahole` when the target config enables module BTF. Report a clear failure
  rather than silently building with GCC 15 against 7.3 headers.
- Build and verify the module against the target's official headers; require
  `vermagic` == target `uname -r`, `depends: cfg80211`, Broadcom PCI alias,
  `license: MIXED/Proprietary`, no `request_firmware`.
- Hardware load/association on each normal distro remains unverified here;
  Phase 3/4 must add target-host tests. Fedora/Arch also need official package
  and network-backend adapters, not just this driver compile.

## Artifacts and legal note

- No compiled `wl.ko`, `.deb`, header package or source package is committed.
- Source and headers were fetched only from official hosts
  (`security.debian.org`, `deb.debian.org`, `archive.ubuntu.com`,
  `dl.fedoraproject.org`, `geo.mirror.pkgbuild.com`); broadcom-sta is Debian
  non-free and remains subject to Broadcom's Software License Agreement.
- Compatibility patch source diff:
  `drivers/broadcom-wl/patches/normal-distro-kernel-7.3-strscpy.patch`; notes
  in `drivers/broadcom-wl/patches/README.md`.
