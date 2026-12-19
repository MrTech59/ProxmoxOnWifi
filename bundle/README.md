# Proxmox Wi-Fi Edition — offline host bundle (Mac mini 2014)

This zip sets up Wi-Fi on a **stock Proxmox VE 9.3-1 install** (`7.0.14-30-pve`
kernel) on a Mac mini 2014 (Macmini7,1, Broadcom BCM4360) **after** Proxmox has
been installed over Ethernet with the official ISO. No custom ISO and no
internet access on the target are needed: the bundle carries `wl.ko`, all
packages, userspace tools, regulatory data, and the host/guest networking
scripts.

## Build locally (official sources only)

No compiled driver, `.deb` or zip is stored in Git. `bundle/build-locally.sh`
is the workflow front door. Interactive runs ask which target to build before
any validation, download or cache write:

```text
Proxmox Wi-Fi Edition - build workflow
What are you building for?
  1) Proxmox VE host bundle (existing pinned workflow) [default]
  2) Normal Linux distro bundle (not implemented yet)
Select [1/2] (default 1):
```

- **Proxmox workflow** — existing pinned Debian 13 + Proxmox headers flow,
  implemented and verified. Build on Debian 13 (or WSL2 Debian 13) with
  `curl ca-certificates build-essential bc dpkg-dev kmod binutils jq perl zip unzip`:

  ```bash
  bash bundle/build-locally.sh --target proxmox
  # scratch/caches: /var/tmp/pwe-local-bundle
  # driver build:   /var/tmp/pwe-wlbuild (fixed so pinned reproducible hashes match)
  # output:         dist/pwe-wifi-bundle-pve9.3-1-7.0.14-30-pve.zip (+ .sha256)
  ```

- **Normal Linux distro workflow (Phase 3, Tier 1 Debian/Ubuntu)** — run on
  the target Debian/Ubuntu host with matching kernel headers installed and
  official APT sources configured:

  ```bash
  bash bundle/build-locally.sh --target distro
  # optional: --headers DIR (default /lib/modules/$(uname -r)/build)
  # output: dist/pwe-wifi-distro-<id>-<version>-<amd64>-<kernel>.zip (+ .sha256)
  ```

  It detects `/etc/os-release`, verifies x86_64/`amd64`, checks kernel headers
  + `CONFIG_CFG80211`, requires GCC 16+ for Linux 7.3+ headers, fetches the
  pinned official Debian non-free `broadcom-sta` source, applies the
  normal-distro `strscpy` compatibility patch, builds/verifies `wl.ko` and a
  local driver `.deb`, downloads the runtime userspace package closure from
  the configured distro APT sources (`wpasupplicant`, `iw`, `rfkill`,
  `wireless-regdb`, `isc-dhcp-client`, `iputils-ping` + dependencies), and
  packs an offline bundle with `install.sh`, NetworkManager/netplan/ifupdown
  adapters, recovery/verify units and USB logging. It does **not** configure
  Proxmox bridges or guest NAT. See `docs/normal-distro-mode.md` and
  `docs/normal-distro-feasibility.md`.

  Fedora 45 / Arch rolling feasibility (GCC 16 + `strscpy` patch + pahole) is
  proven in Phase 2; their package/network adapters are Phase 4.

For automation, pass `--target proxmox|distro` or set `PWE_TARGET`.
Non-interactive runs without either default to `proxmox` with a notice,
preserving existing scripts. `--target` is consumed by the front door and not
forwarded to the mode script.

### Windows (WSL2 wrapper)

Native Windows cannot compile the Linux kernel module, so the Windows wrapper
runs the same build inside WSL2:

```bat
:: from Explorer or cmd (pauses at the end so you can read the result)
bundle\build-locally.cmd

:: or directly
powershell -NoProfile -ExecutionPolicy Bypass -File bundle\build-locally.ps1
```

Interactive wrapper runs prompt for the workflow (Proxmox or normal Linux
distro) before probing WSL. Proxmox runs through WSL2; normal Linux distro
builds must run on the target Debian/Ubuntu host itself (kernel headers/APT
closure), so selecting it on Windows prints that instruction and exits without
touching WSL or the repo. Non-interactive runs default to `proxmox`; pass
`--target proxmox` or `PWE_TARGET=proxmox` for scripts.

Proxmox mode requires Windows 10 2004+ or Windows 11 with WSL2 and a **Debian 13
(trixie)** WSL distribution. If it is missing, run from an elevated PowerShell
`wsl --install -d Debian`, reboot if prompted, then rerun the wrapper. The
wrapper:

- auto-detects a Debian 13 WSL distribution (override with `PWE_WSL_DISTRO`)
- installs missing build packages once with `apt-get` inside that Debian WSL
  (`curl ca-certificates build-essential bc dpkg-dev kmod binutils jq perl zip unzip`)
- translates Windows `--work`/`--out` paths to WSL paths and forwards other options
- runs `bundle/build-locally.sh` and prints the output directory

For automation, set `PWE_NO_PAUSE=1` to skip the `.cmd` end pause. WSL2/Linux is
still the build backend; this wrapper removes the manual Linux command line,
not the Linux kernel build requirement.

The script validates every pinned URL and downloads **only** from official
hosts: `https://deb.debian.org`, `https://security.debian.org` and
`https://download.proxmox.com` (HTTPS verified, pinned SHA-256/size, reject
redirects to other hosts). It fetches Debian's non-free `broadcom-sta-dkms`
source package and Proxmox headers, compiles `wl.ko` locally, then runs the
existing payload and bundle builders. Generated artifacts live only under
`dist/` and `/var/tmp` (both git-ignored).

Legal notice: Broadcom `wl` and its embedded firmware are proprietary under
Broadcom's Software License Agreement. This script only automates an official
Debian non-free package fetch/build on a machine with a Broadcom device; it
grants no redistribution rights. Do not commit, release or share the built
`.deb`, `wl.ko`, zip or any ISO containing them without legal review.

## What's in the zip

```text
pwe-wifi-bundle/
├── install.sh                     # run this on the Proxmox host (as root)
├── README.md
├── SHA256SUMS                     # verified by install.sh before any change
├── payload/
│   ├── wl.ko                      # BCM4360 wl.ko for 7.0.14-30-pve (pinned)
│   ├── debs/                      # 7 pinned Wi-Fi .debs (driver, wpasupplicant, iw, rfkill, wireless-regdb, libnl-genl-3-200, libpcsclite1)
│   ├── extra-debs/                # Debian trixie prerequisites (libnl runtime, libdbus, readline, dnsmasq-base + libs)
│   └── live-files/                # staged tools/libs/regdb + payload apply hook + payload env
├── wifi/                          # scan/connect CLI (writes /run/proxmox-wifi/result.env + psk)
├── host-net/                      # persistent Wi-Fi config, boot recovery/verify units, repair tool
└── guest-net/                     # routed/NAT guest bridge (vmbr100, no Wi-Fi bridging) + dedicated dnsmasq DHCP
```

## On the Mac mini (target)

Prerequisite: stock Proxmox VE 9.3-1 is already installed and the host is
running kernel `7.0.14-30-pve` (the default kernel of that ISO). Ethernet is
still connected for this step.

1. Copy the zip to the host and unpack it:

   ```bash
   scp pwe-wifi-bundle-pve9.3-1-7.0.14-30-pve.zip root@<eth-ip>:/root/
   ssh root@<eth-ip>
   cd /root
   unzip pwe-wifi-bundle-pve9.3-1-7.0.14-30-pve.zip
   # if unzip is missing: python3 -m zipfile -e pwe-wifi-bundle-pve9.3-1-7.0.14-30-pve.zip .
   cd pwe-wifi-bundle
   ```

2. Run the installer as root:

   ```bash
   # interactive: scans, lets you pick the network, prompts (silently) for the passphrase
   bash install.sh

   # non-interactive examples
   bash install.sh --ssid "MyWiFi" --psk-file /root/wifi.psk
   printf '%s\n' 'my-passphrase' | bash install.sh --ssid "MyWiFi" --psk-stdin
   bash install.sh --ssid "GuestNet" --open
   bash install.sh --ssid "MyWiFi" --psk-file /root/wifi.psk \
        --method static --cidr 192.168.1.50/24 --gateway 192.168.1.1 --dns 192.168.1.1
   ```

   The script verifies the bundle checksums, checks the running kernel, installs
   the missing packages offline with `dpkg -i`, installs `wl.ko` + depmod
   metadata + regulatory data + tools, loads `wl`, connects with
   `wpa_supplicant`, writes persistent configuration, provisions guest NAT,
   then activates it (`ifreload -a` + systemd units).

3. Default role on an Ethernet-installed host: **`uplink`** — Ethernet
   management (`vmbr0`/`eth0`) stays untouched and Wi-Fi is added as an
   auxiliary path (static Wi-Fi gets `metric 100`; DHCP Wi-Fi's default route
   is demoted by the dhclient hook). If Ethernet is unplugged, Wi-Fi carries
   management and guest traffic. Options:

   - `--role mngmt` — treat Wi-Fi as management (also rewrites `/etc/resolv.conf`
     for Wi-Fi DNS; useful on a host with no Ethernet management stanzas).
   - `--dhcp-dns` — for role uplink with DHCP, let the Wi-Fi lease manage
     `/etc/resolv.conf` instead of keeping the Ethernet DNS.
   - `--no-guest-net` / `--guest-no-dhcp` / `--guest-cidr` / `--guest-bridge` /
     `--guest-dns` — guest networking is provisioned by default (`vmbr100`,
     `bridge-ports none`, NAT, dedicated dnsmasq DHCP on `10.10.10.0/24`;
     dnsmasq-base is bundled, so guest DHCP works offline). `--guest-dns IP`
     overrides the DNS server advertised to guests.

4. After activation:

   - Proxmox GUI: `https://<wlan-ip>:8006/` (the script prints the Wi-Fi IP).
   - Attach VM/CT NICs to `vmbr100` (`qm set <vmid> --net0 virtio=...,bridge=vmbr100`,
     `pct set <ctid> -net0 name=eth0,bridge=vmbr100`). Wi-Fi is never bridged.
   - Unplug Ethernet once you're satisfied; Wi-Fi persistence, recovery and
     verification units take over on boot.

## Running from a USB drive + logs

The bundle is USB-friendly: it has no symlinks, scripts are invoked with
`bash`, and installed helper modes are set with `install -m`, so it works from
FAT32/exFAT sticks mounted without exec permissions.

On any machine, extract the zip onto the stick; on the Mac mini:

```bash
lsblk -f                                   # find the USB partition, e.g. sdb1
mkdir -p /mnt/usb
mount /dev/sdb1 /mnt/usb                   # FAT32/exFAT (PVE has vfat; exfat needs a package)
cd /mnt/usb/pwe-wifi-bundle
bash install.sh --ssid "MyWiFi"            # passphrase prompted silently
sync && umount /mnt/usb
```

If you prefer a passphrase file, put it on the stick and pass
`--psk-file /mnt/usb/wifi.psk`, then delete it afterwards — the bundle never
writes the passphrase to the log or config (only its 64-hex hash).

Logging (automatic):

- Full transcript: `<bundle>/logs/install-<UTC>-<pid>.log`, i.e.
  `/mnt/usb/pwe-wifi-bundle/logs/…` when run from the stick.
- Summary: `<bundle>/logs/install-result.txt` (exit code, role, interface,
  SSID, activation/verification state; no secrets).
- Host copies: `/var/log/proxmox-wifi-install.log` and
  `/var/log/proxmox-wifi-install-result.txt`.
- Override the directory with `--log-dir DIR`; if the bundle directory is
  read-only the log falls back to `/var/log`.
- The script appends a final `finished <UTC> (exit=N)` marker in the log on
  every exit path (including failures).

## Re-running / changing Wi-Fi settings

```bash
cd /root/pwe-wifi-bundle
bash install.sh --skip-install --ssid "NewWiFi" --psk-file /root/new.psk
```

`--skip-install` skips packages/driver and only reconnects + rewrites the owned
persistent config (all generated files carry the Proxmox Wi-Fi Edition marker
and are safe to regenerate). `--install-only` only installs packages/driver and
stops. `--no-activate` writes config without `ifreload` (reboot to apply).

## Status / recovery on the host

```bash
proxmox-wifi-repair status       # config, link, association, IP, routes, resolv.conf
proxmox-wifi-repair reconnect
proxmox-wifi-repair dns-refresh
proxmox-wifi-repair ethernet     # print wired fallback procedure
journalctl -b -t proxmox-wifi
cat /run/proxmox-wifi/host-status.env /run/proxmox-wifi/recover-status.env
```

Manual re-apply from the bundle (after `--skip-install` is not desired):

```bash
bash /usr/share/proxmox-wifi/host-net/bin/pwe-host-net-apply.sh \
    --target-root / --state-dir /run/proxmox-wifi --role uplink
bash /usr/share/proxmox-wifi/guest-net/bin/pwe-guest-net-apply.sh --target-root / --dhcp
```

## Rollback

```bash
systemctl disable --now proxmox-wifi-recover.service proxmox-wifi-verify.service \
    proxmox-wifi-guestnat.service proxmox-wifi-guestdhcp.service
rm -f /etc/systemd/system/proxmox-wifi-recover.service /etc/systemd/system/proxmox-wifi-verify.service \
      /etc/systemd/system/proxmox-wifi-guestnat.service /etc/systemd/system/proxmox-wifi-guestdhcp.service
rm -f /etc/systemd/system/multi-user.target.wants/proxmox-wifi-*.service
rm -f /etc/network/interfaces.d/zz-proxmox-wifi /etc/network/interfaces.d/zz-proxmox-wifi-guests
rm -f /etc/sysctl.d/90-pve-wifi-guest-nat.conf /etc/sysctl.d/90-pve-wifi-uplink-route.conf
rm -f /etc/systemd/network/10-proxmox-wifi.link
sysctl -w net.ipv4.conf.all.ignore_routes_with_linkdown=0
bash /usr/share/proxmox-wifi/guest-net/bin/pwe-guest-net-apply.sh --target-root / --remove
systemctl daemon-reload
ifreload -a
# packages: dpkg -r pve-broadcom-sta-wl wpasupplicant iw rfkill wireless-regdb libnl-genl-3-200 libpcsclite1
```

`/etc/network/interfaces` and `/etc/resolv.conf.pve-static` are written
atomically; keep a copy/backup before manual edits.

## Limitations

- Pinned to Proxmox VE 9.3-1 / kernel `7.0.14-30-pve` and BCM4360 (Macmini7,1).
  A kernel upgrade orphans `wl.ko` until `pve-broadcom-sta-wl` is rebuilt.
- WPA2-PSK or open networks only; IPv4 only; no WPA3/802.1X/IPv6.
- Wi-Fi must not be a bridge port; guest traffic uses the routed `vmbr100` NAT
  bridge (`guest-net`), which relies on nftables/iptables as provided by PVE.
- If the persistent interface is renamed (`wlan0` vs the current kernel name),
  the installer skips `ifreload` and asks for a reboot so the udev `.link` name
  applies.
- Broadcom `wl` is proprietary; do not redistribute the zip publicly without
  checking `docs/risk-register.md`.
