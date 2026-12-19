# Proxmox Wi-Fi Edition — offline bundle for a normal Linux distro

This bundle sets up host Wi-Fi on a **Debian or Ubuntu** host (x86_64) whose
kernel headers were used to build it. It carries a locally compiled Broadcom
`wl` kernel module, its driver `.deb`, and the offline userspace Wi-Fi package
closure. No Proxmox bridge/guest networking (`vmbr0`/`vmbr100`) or PDM setup is
created by this workflow.

Target build metadata is in `payload/distro.env` (`PWE_DISTRO_ID`,
`PWE_DISTRO_VERSION`, `PWE_KVER`, `PWE_KARCH`, driver hashes).

## Requirements on the target host

- Same distro release (`PWE_DISTRO_ID`/`PWE_DISTRO_VERSION`) and exact kernel
  (`uname -r` == `PWE_KVER`) used during the build.
- `dpkg`, `dpkg-deb`, `dpkg-query`, `modprobe`, `depmod`, `ip`, `iw`, and a
  supported network backend already installed:
  - **NetworkManager** (`nmcli`; Debian/Ubuntu)
  - **netplan** (Ubuntu default)
  - **ifupdown** (`ifup`/`ifdown`; Debian minimal/server)
- Broadcom BCM4360 / Mac mini 2014 or compatible Broadcom PCI device.

## Usage

Run as root from the extracted bundle directory (or from a USB stick):

```bash
sudo bash install.sh
sudo bash install.sh --ssid "MyWiFi"                    # prompts for passphrase silently
sudo bash install.sh --ssid "MyWiFi" --psk-file /root/wifi.psk
sudo bash install.sh --ssid "MyWiFi" --backend netplan
sudo bash install.sh --ssid "MyWiFi" --method static \
     --cidr 192.168.1.50/24 --gateway 192.168.1.1 --dns 192.168.1.1
sudo bash install.sh --skip-install --ssid "NewWiFi" --psk-file /root/new.psk
```

Options:
- `--backend auto|networkmanager|netplan|ifupdown` (default `auto`: Ubuntu+netplan, then NetworkManager, then ifupdown)
- `--iface IFACE` (default auto-detect the wireless interface)
- `--open` for an intentionally open network (insecure)
- `--method dhcp|static`, `--cidr`, `--gateway`, `--dns`
- `--skip-install` reuse already-installed packages/driver
- `--no-activate` write persistent config without activating/verifying it now
- `--log-dir DIR` override log location
- `--help`

## What the installer does

1. Verifies bundle/payload checksums, distro release, architecture, kernel
   release (`PWE_KVER`), `cfg80211` availability and root privileges.
2. Installs the offline driver + userspace `.deb`s (`dpkg -i`; already-installed
   package versions are skipped).
3. Loads `wl` (blacklisting conflicting `bcma`/`b43`/`brcmfmac`/`ssb` modules).
4. Detects the wireless interface, optionally scans for SSIDs, collects the
   SSID/passphrase, writes persistent config through the selected backend
   (`/etc/NetworkManager/system-connections/pwe-wifi.nmconnection`,
   `/etc/netplan/90-pwe-wifi.yaml`, or `/etc/network/interfaces.d/pwe-wifi`),
   activates it and verifies an IPv4 address.
5. Installs `/usr/local/sbin/pwe-wifi-recover`,
   `/usr/local/sbin/pwe-wifi-verify`, and systemd units
   `pwe-wifi-recover.service` / `pwe-wifi-verify.service` for boot recovery.
6. Writes a full transcript and summary to `logs/` next to the bundle
   (`install-<UTC>-<pid>.log`, `install-result.txt`) and copies them to
   `/var/log/pwe-wifi-install.log` / `/var/log/pwe-wifi-install-result.txt` when
   running from a writable USB/bundle directory.

Reconfigure later without reinstalling packages:

```bash
sudo bash install.sh --skip-install --ssid "NewWiFi" --psk-file /root/new.psk
```

Rollback (removes backend config, host metadata and recovery units):

```bash
sudo bash distro-net/bin/pwe-distro-net-apply.sh --remove --backend auto
```

The installer/tool code is in `payload/`, `distro-net/`, and `wifi/lib/`.

## Logs and secrets

- Passphrase is never written to logs or `install-result.txt`.
- Stored only in the mode-0600 backend config (or as a WPA PSK hash for
  ifupdown). `/etc/pwe-wifi/host.env` contains non-secret metadata only.

## Legal notice

Broadcom `wl` and its embedded firmware are proprietary under Broadcom's
Software License Agreement. This bundle is built locally from Debian's official
non-free `broadcom-sta-dkms` source and official distro packages; it grants no
redistribution rights. Do not commit, release or share built `.deb`, `wl.ko`,
zip or ISO artifacts without legal review.
