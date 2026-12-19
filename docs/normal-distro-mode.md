# Normal Linux distro mode (Phase 3, Tier 1: Debian/Ubuntu)

Phase 3 adds a normal-distro host Wi-Fi workflow alongside the unchanged
Proxmox workflow. The front door (`bundle/build-locally.sh`) prompts for
`proxmox` or `distro`; `--target distro` / `PWE_TARGET=distro` selects this
mode non-interactively.

## Scope

- **Targets:** Debian 13 and Ubuntu LTS (24.04 / 26.04) on x86_64/amd64.
- **Normal-distro output:** per-target offline zip built on the target host
  using its installed kernel headers and configured distro APT sources.
- **No Proxmox artifacts in normal mode:** no `vmbr0`/`vmbr100`, guest NAT,
  dnsmasq guest DHCP, PDM, ifupdown2 Proxmox stanzas, or `/etc/pve-wifi`.
- **Proxmox workflow unchanged:** `bundle/lib/mode-proxmox.sh` remains the
  pinned Debian 13 + Proxmox headers path with its existing hashes.

## Build requirements (on the target Debian/Ubuntu host)

- `linux-headers-$(uname -r)` (or equivalent kernel headers directory;
  override with `--headers DIR` when building in a chroot/staging environment
  with matching headers). Headers must contain `Makefile`, `Module.symvers`,
  `.config`, and `CONFIG_CFG80211=y|m`.
- `apt-get`/`apt-cache` configured with official distro APT sources,
  `dpkg-deb`/`dpkg-query`, `gcc`, `make`, `patch`, `nm`, `modinfo` (`kmod`),
  `curl`, `jq`, `perl`, `zip`, `unzip`, `tar`.
- Linux 7.3+ kernel headers require **GCC 16+** (GCC 15 fails on kernel
  `counted_by` attributes; verified in Phase 2).
- Ethernet/internet during build (packages/source download); the generated
  bundle installs offline.

## Build command

```bash
bash bundle/build-locally.sh --target distro
# optional:
#   --work DIR      scratch/cache root (default /var/tmp/pwe-distro-build)
#   --out DIR       output dir (default <repo>/dist)
#   --headers DIR   target kernel headers (default /lib/modules/$(uname -r)/build)
```

Steps:
1. Detect `/etc/os-release` `ID`/`VERSION_ID` (Debian/Ubuntu only) and
   architecture (`x86_64`, dpkg `amd64`).
2. Read kernel release from `include/config/kernel.release` (fallback:
   `linux-headers-<kver>` dirname); verify `CONFIG_CFG80211`.
3. Fetch the pinned official Debian non-free `broadcom-sta-dkms` source
   package (`SHA-256 9ec80b5b…73a05`, from `deb.debian.org`).
4. Compile locally with `drivers/broadcom-wl/build-normal.sh`:
   - apply `drivers/broadcom-wl/patches/normal-distro-kernel-7.3-strscpy.patch`
     uniformly (verified safe on 6.8/6.12/7.0/7.3 targets)
   - `make KBUILD_DIR=<headers>`, verify `modinfo`/`nm` (vermagic == target,
     `depends: cfg80211`, Broadcom PCI alias, `MIXED/Proprietary`, no
     `request_firmware`)
   - package driver as `.deb` with `drivers/broadcom-wl/package-distro-deb.sh`
     (`pwe-broadcom-sta-wl_<version>+pwe1+<distro><version>_amd64.deb`, module
     at `/lib/modules/<kver>/updates/pwe-wifi/wl.ko`, blacklist/autoload/docs).
5. Resolve the runtime userspace offline package closure from configured APT
   sources (`wpasupplicant`, `iw`, `rfkill`, `wireless-regdb`,
   `isc-dhcp-client`, `iputils-ping` + recursive `Depends`/`PreDepends`; skip
   virtual packages with no candidate) and download `.deb`s via
   `apt-get download`.
6. Assemble `payload/` (`wl.ko`, driver + runtime `.deb`s, `packages.tsv`,
   `distro.env`, `SHA256SUMS`) and build the zip with
   `bundle/build-wifi-distro-bundle.sh`:

```text
dist/pwe-wifi-distro-<id>-<version>-amd64-<kernel>.zip
dist/pwe-wifi-distro-<id>-<version>-amd64-<kernel>.zip.sha256
```

Bundle contents:
- `install.sh` (`bundle/install-wifi-distro.sh`)
- `README.md` (`bundle/README-distro.md`)
- `payload/` (`distro.env`, `wl.ko`, `debs/*.deb`, `packages.tsv`, `SHA256SUMS`)
- `distro-net/bin/pwe-distro-net-apply.sh` + `distro-net/README.md`
- `wifi/lib/pwe-wifi-common.sh`, `wifi/lib/pwe-wifi-backend.sh` (reused T5
  interface detection/scan scanning helpers)
- root `SHA256SUMS`

## Installer (`install.sh`)

Options: `--ssid`, `--psk-file`, `--psk-stdin`, `--open`, `--iface`,
`--backend auto|networkmanager|netplan|ifupdown`, `--method dhcp|static`,
`--cidr`, `--gateway`, `--dns`, `--timeout`, `--skip-install`, `--no-activate`,
`--log-dir`, `--help`.

Flow:
1. Preflight: root on live host (or staging via `PWE_DISTRO_ROOT`), tool
   availability, bundle + payload SHA-256 verification, distro release match,
   exact kernel `uname -r == PWE_KVER`, `cfg80211` presence, payload
   `wl.ko`/driver `.deb` checksum/size verification.
2. Offline `dpkg -i` of driver + runtime `.deb`s not already satisfied
   (installed versions skipped; driver reinstalled only if exact version/module
   hash absent), `depmod -a` on live root; verifies installed `wl.ko` matches
   `PWE_WL_KO_SHA256`.
3. Installs runtime adapter/wifi files under `/usr/share/pwe-wifi/`, loads
   `wl` (unloading conflicting `bcma`/`b43`/`brmcfmac`/`ssb` modules) on live
   root, detects wireless interface via reused T5 backend libs.
4. Collects SSID (interactive scan or `--ssid`) and WPA2 passphrase (file,
   stdin, hidden prompt, or `--open`), writes persistent config with
   `pwe-distro-net-apply.sh` (NetworkManager/netplan/ifupdown), activates it,
   waits up to `--timeout` for IPv4, optionally pings gateway, writes
   `/run/pwe-wifi/result.env` (mode 600, no PSK).
5. Logs full transcript + `install-result.txt` under `logs/` next to the
   bundle (USB) and copies to `/var/log/pwe-wifi-install.{log,result.txt}` on a
   live host; exit trap records nonzero failures too. No passphrase is written
   to logs/summary.

## Backends and recovery

See `distro-net/README.md`: NetworkManager keyfile (0600), netplan YAML (0600,
0600 file permissions required by netplan), ifupdown drop-in (0600, WPA PSK
hashed via `wpa_passphrase`, source line ensured in `/etc/network/interfaces`).
Each apply writes `/etc/pwe-wifi/host.env` (non-secret),
`/usr/local/sbin/pwe-wifi-recover`, `/usr/local/sbin/pwe-wifi-verify`, and
`pwe-wifi-recover.service`/`pwe-wifi-verify.service` + wants symlinks.

## Tests (mocked, no hardware/root required)

- `distro-net/tests/test-distro-net.sh` — 33 checks: three backend renders,
  DHCP/static/open/hex PSK, escaping, modes/secrets, auto-detection, mock
  activation/removal, recovery units, fail-closed validation.
- `drivers/broadcom-wl/tests/test-package-distro-deb.sh` — 13 checks: driver
  package metadata/contents/modes, wrong vermagic/unsafe metadata rejection.
- `bundle/tests/test-build-wifi-distro-bundle.sh` — 15 checks: payload
  verification, zip naming/staging/modes/checksums, fail-closed inputs.
- `bundle/tests/test-install-wifi-distro.sh` — 20 checks: staging-root install
  through the adapter, logs/summary/no-secret checks, kernel/distro/checksum/
  SSID guards, skip-install guard.
- `bundle/tests/test-build-locally-dispatch.sh` — 23 checks with PTY (front
  door prompt/target dispatch including real mode-distro validation/help).

## Smoke build evidence

Phase 3 smoke build on Debian 13 WSL (Debian 13.5, GCC 14.2.0-19) against
official Debian 13 headers `6.12.122+deb13-amd64` (packages
`linux-headers-6.12.122+deb13-amd64`, `linux-headers-6.12.122+deb13-common`,
`linux-kbuild-6.12.122+deb13` from official Debian archive; headers path
overridden with `--headers` because WSL itself runs the WSL kernel):

```text
bash bundle/build-locally.sh --target distro \
  --headers /var/tmp/.../linux-headers-6.12.122+deb13-amd64 \
  --work /var/tmp/pwe-phase3-smoke-work \
  --out /var/tmp/pwe-phase3-smoke-out
```

Result:
- `wl.ko` `f3e82582aec131ba88c75ec5a22a356b6c0e29ce8644250da60cd535ed84e6ac`
  (9,880,888 bytes, vermagic `6.12.122+deb13-amd64`, patched source)
- driver .deb `d62074017538c9d2d044ee2df3519b0445880f8c755e8020faf40a5e8dcd8f29`
  (1,937,992 bytes)
- 69 runtime package closure `.deb`s (18 MB), total zip 23,736,359 bytes:
   `pwe-wifi-distro-debian-13-amd64-6.12.122+deb13-amd64.zip`
  SHA-256 `ece6b3d3e050f5fa0d53662ee2a4a9a867b3ac36d0656dc3eda9228fd759486c`
- payload/root checksum files generated and verified by installer tests.

Not yet hardware-tested: loading `wl`, association, DHCP/static activation and
backend persistence on real Debian/Ubuntu machines remain Phase 4/hardware
validation. Fedora 45 / Arch adapters are Phase 4.
